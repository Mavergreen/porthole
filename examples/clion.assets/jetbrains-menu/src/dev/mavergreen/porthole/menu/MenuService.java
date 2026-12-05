package dev.mavergreen.porthole.menu;

import com.google.gson.JsonObject;
import com.google.gson.JsonParser;
import com.google.gson.JsonPrimitive;
import com.intellij.openapi.Disposable;
import com.intellij.openapi.application.ApplicationManager;
import com.intellij.openapi.application.ModalityState;
import com.intellij.openapi.diagnostic.Logger;
import com.intellij.openapi.project.ProjectManager;
import com.intellij.openapi.wm.IdeFocusManager;
import com.intellij.openapi.wm.WindowManager;

import java.awt.Component;
import java.io.BufferedInputStream;
import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.net.ConnectException;
import java.net.StandardProtocolFamily;
import java.net.UnixDomainSocketAddress;
import java.nio.ByteBuffer;
import java.nio.channels.Channels;
import java.nio.channels.ServerSocketChannel;
import java.nio.channels.SocketChannel;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.attribute.PosixFilePermissions;
import java.util.Map;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.ConcurrentLinkedDeque;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.ScheduledExecutorService;
import java.util.concurrent.TimeUnit;
import java.util.function.BiConsumer;

public final class MenuService implements Disposable {
    private static final Logger LOG = Logger.getInstance(MenuService.class);
    private final Path path = Path.of(System.getenv("PORTHOLE_JETBRAINS_MENU_SOCKET"));
    private final ScheduledExecutorService worker = Executors.newScheduledThreadPool(2, MenuService::workerThread);
    private final ExecutorService reader = Executors.newSingleThreadExecutor(MenuService::workerThread);
    private final InWindowMenus inWindowMenus = new InWindowMenus();
    private volatile ServerSocketChannel server;
    private volatile SocketChannel connection;
    private volatile Session active;
    private volatile boolean disposed;

    private record MenuRequest(int group, boolean retry) {}

    private static final class Session {
        final SocketChannel socket;
        final JetBrainsMenus menus = new JetBrainsMenus();
        final GuestMacKeymap guestMacKeymap;
        boolean reportedMacKeymap;
        final ConcurrentLinkedDeque<MenuRequest> requested = new ConcurrentLinkedDeque<>();
        Map<Integer, MenuWire.State> previous = Map.of();
        volatile int revision;
        volatile boolean replacingSnapshot;

        Session(SocketChannel socket, boolean wantsMacKeymap) {
            this.socket = socket;
            guestMacKeymap = wantsMacKeymap ? new GuestMacKeymap() : null;
        }
    }

    private static Thread workerThread(Runnable task) {
        Thread thread = new Thread(task, "Porthole JetBrains menus");
        thread.setDaemon(true);
        return thread;
    }

    public MenuService() {
        worker.execute(this::listen);
    }

    private void listen() {
        try (var listener = ServerSocketChannel.open(StandardProtocolFamily.UNIX)) {
            var address = UnixDomainSocketAddress.of(path);
            discardStaleSocket(address);
            listener.bind(address);
            server = listener;
            try {
                if (disposed) return;
                Files.setPosixFilePermissions(path, PosixFilePermissions.fromString("rw-------"));
                LOG.info("Porthole live menu socket ready");
                worker.scheduleWithFixedDelay(this::refresh, 0, 250, TimeUnit.MILLISECONDS);
                while (!disposed) replaceConnection(listener.accept());
            } finally {
                Files.deleteIfExists(path);
            }
        } catch (IOException | RuntimeException unavailable) {
            if (!disposed) LOG.warn("Porthole live menus unavailable", unavailable);
        }
    }

    private void discardStaleSocket(UnixDomainSocketAddress address) throws IOException {
        if (!Files.exists(path, java.nio.file.LinkOption.NOFOLLOW_LINKS)) return;
        int mode = (int) Files.getAttribute(path, "unix:mode", java.nio.file.LinkOption.NOFOLLOW_LINKS);
        if ((mode & 0170000) != 0140000) throw new IOException("Menu socket path is in use");
        try (var probe = SocketChannel.open(StandardProtocolFamily.UNIX)) {
            probe.connect(address);
            throw new IOException("Menu socket already has a listener");
        } catch (ConnectException stale) {
            Files.delete(path);
        }
    }

    private synchronized void replaceConnection(SocketChannel socket) {
        if (disposed) {
            close(socket);
            return;
        }
        SocketChannel old = connection;
        endSession();
        connection = socket;
        close(old);
        reader.execute(() -> serve(socket));
    }

    private void serve(SocketChannel socket) {
        try (socket) {
            if (socket != connection) return;
            var input = new BufferedInputStream(Channels.newInputStream(socket));
            var timeout = worker.schedule(() -> close(socket), 5, TimeUnit.SECONDS);
            JsonObject hello;
            try {
                hello = readPacket(input);
            } finally {
                timeout.cancel(false);
            }
            if (hello == null || !new JsonPrimitive("hello").equals(hello.get("t"))
                    || !(hello.get("v") instanceof JsonPrimitive version)
                    || !version.isNumber() || !"1".equals(version.getAsString())
                    || !new JsonPrimitive(true).equals(hello.get("refreshableMenus"))) return;
            var session = new Session(socket, new JsonPrimitive(true).equals(hello.get("guestMacKeymap")));
            synchronized (this) {
                if (socket != connection) return;
                active = session;
            }
            for (JsonObject packet = readPacket(input); packet != null; packet = readPacket(input)) {
                if (!(packet.get("t") instanceof JsonPrimitive type) || !type.isString()) continue;
                int id = MenuWire.positiveInteger(packet, "id");
                int revision = MenuWire.positiveInteger(packet, "revision");
                switch (type.getAsString()) {
                    case "open" -> {
                        if (id > 0 && session.requested.size() < 128) {
                            session.requested.removeIf(request -> request.group() == id);
                            session.requested.addFirst(new MenuRequest(id, false));
                        }
                    }
                    case "invoke" -> {
                        if (id > 0 && revision > 0) onEdt(() -> invoke(session, revision, id));
                    }
                    case "presented" -> {
                        if (revision > 0) onEdt(() -> {
                            if (current(session) && session.revision == revision) {
                                inWindowMenus.setActive(true);
                                if (session.guestMacKeymap != null) session.guestMacKeymap.activate();
                            }
                        });
                    }
                    default -> {}
                }
            }
        } catch (IOException | RuntimeException disconnected) {
            // The viewer can disconnect or replace this socket at any time.
        } finally {
            synchronized (this) {
                if (connection == socket) {
                    endSession();
                    connection = null;
                }
            }
        }
    }

    private static JsonObject readPacket(InputStream input) throws IOException {
        var line = new ByteArrayOutputStream();
        for (int value; (value = input.read()) != -1; ) {
            if (value == '\n') {
                var json = JsonParser.parseString(line.toString(StandardCharsets.UTF_8));
                if (!json.isJsonObject()) throw new IOException("Expected a menu message object");
                return json.getAsJsonObject();
            }
            if (line.size() >= 8192) throw new IOException("Menu message too large");
            line.write(value);
        }
        return null;
    }

    private void refresh() {
        Session session = active;
        if (session == null) return;
        MenuRequest request = session.revision == 0 ? null : session.requested.pollFirst();
        try {
            if (session.guestMacKeymap != null && session.revision != 0) {
                Boolean usingMac = evaluate(session,
                        (focus, result) -> result.complete(session.guestMacKeymap.active()), 2);
                if (usingMac != null && usingMac != session.reportedMacKeymap) {
                    var keyboard = new JsonObject();
                    keyboard.addProperty("t", "keyboard");
                    keyboard.addProperty("macKeymap", usingMac);
                    send(session, keyboard);
                    session.reportedMacKeymap = usingMac;
                }
            }
            if (session.revision == 0 || Boolean.TRUE.equals(evaluate(session,
                    (focus, result) -> result.complete(session.menus.frameChanged(focus)), 2))) {
                int revision = session.revision + 1;
                session.replacingSnapshot = true;
                try {
                    JetBrainsMenus.Snapshot snapshot = evaluate(session,
                            (focus, result) -> session.menus.snapshot(focus, revision, result), 12);
                    if (snapshot == null || !current(session)) return;
                    session.revision = revision;
                    session.previous = Map.of();
                    session.requested.clear();
                    send(session, snapshot.packet());
                    snapshot.groups().forEach(group -> session.requested.addLast(new MenuRequest(group, false)));
                } finally {
                    session.replacingSnapshot = false;
                }
                return;
            }
            if (request != null) {
                JsonObject subtree = evaluate(session,
                        (focus, result) -> session.menus.populate(request.group(), focus, result), 4);
                if (subtree != null) send(session, subtree);
                else retry(session, request);
                return;
            }
            Map<Integer, MenuWire.State> states = evaluate(session, session.menus::shortcutStates, 2);
            if (states == null) states = MenuWire.disabled(session.previous);
            var changes = MenuWire.delta(session.previous, states);
            if (!changes.isEmpty()) send(session, MenuWire.deltaPacket(changes));
            session.previous = states;
        } catch (java.util.concurrent.TimeoutException busy) {
            retry(session, request);
        } catch (java.util.concurrent.CancellationException cancelled) {
            retry(session, request);
        } catch (java.util.concurrent.ExecutionException unavailable) {
            if (unavailable.getCause() instanceof java.util.concurrent.CancellationException) {
                retry(session, request);
            } else {
                LOG.warn("Unable to update Porthole live menus", unavailable.getCause());
                close(session.socket);
            }
        } catch (IOException disconnected) {
            close(session.socket);
        } catch (InterruptedException stopped) {
            Thread.currentThread().interrupt();
        }
    }

    private void retry(Session session, MenuRequest request) {
        if (request != null && !request.retry() && current(session)) {
            session.requested.addLast(new MenuRequest(request.group(), true));
        }
    }

    private <T> T evaluate(Session session, BiConsumer<Component, CompletableFuture<T>> operation, int seconds)
            throws java.util.concurrent.TimeoutException, java.util.concurrent.ExecutionException, InterruptedException {
        var result = new CompletableFuture<T>();
        onEdt(() -> {
            if (!current(session) || result.isDone() || ModalityState.current() != ModalityState.nonModal()) {
                result.complete(null);
                return;
            }
            try {
                Component focus = currentFocus();
                if (focus == null) result.complete(null);
                else operation.accept(focus, result);
            } catch (RuntimeException | LinkageError unavailable) {
                result.completeExceptionally(unavailable);
            }
        });
        try {
            return result.get(seconds, TimeUnit.SECONDS);
        } finally {
            result.cancel(false);
        }
    }

    private static void onEdt(Runnable task) {
        ApplicationManager.getApplication().invokeLater(task, ModalityState.any());
    }

    private void endSession() {
        Session old = active;
        active = null;
        onEdt(() -> {
            inWindowMenus.setActive(false);
            if (old != null && old.guestMacKeymap != null) old.guestMacKeymap.restore();
        });
    }

    private boolean current(Session session) {
        return !disposed && session == active && session.socket.isOpen();
    }

    private static Component currentFocus() {
        var manager = IdeFocusManager.getGlobalInstance();
        Component focus = manager.getFocusOwner();
        if (focus != null && focus.isShowing()) return focus;
        var window = manager.getLastFocusedIdeWindow();
        if (window == null || !window.isShowing()) {
            var projects = ProjectManager.getInstance().getOpenProjects();
            if (projects.length != 1) return null;
            window = WindowManager.getInstance().getFrame(projects[0]);
        }
        if (window == null || !window.isShowing()) return null;
        Component last = window.getMostRecentFocusOwner();
        return last != null && last.isShowing() ? last : window;
    }

    private void invoke(Session session, int revision, int id) {
        if (!current(session) || session.replacingSnapshot || session.revision != revision
                || ModalityState.current() != ModalityState.nonModal()) return;
        Component focus = currentFocus();
        if (focus != null && !session.menus.frameChanged(focus)) session.menus.invoke(id, focus);
    }

    private void send(Session session, JsonObject packet) throws IOException {
        if (!current(session)) return;
        ByteBuffer bytes = StandardCharsets.UTF_8.encode(packet + "\n");
        if (bytes.remaining() > 240 * 1024) throw new IOException("JetBrains menu exceeds viewer limit");
        while (bytes.hasRemaining()) session.socket.write(bytes);
    }

    private static void close(java.nio.channels.Channel socket) {
        if (socket == null) return;
        try { socket.close(); } catch (IOException ignored) {}
    }

    @Override public synchronized void dispose() {
        disposed = true;
        endSession();
        close(connection);
        connection = null;
        close(server);
        reader.shutdownNow();
        worker.shutdownNow();
    }
}
