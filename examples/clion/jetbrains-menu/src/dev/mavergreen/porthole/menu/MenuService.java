package dev.mavergreen.porthole.menu;

import com.google.gson.JsonObject;
import com.google.gson.JsonParser;
import com.google.gson.JsonPrimitive;
import com.intellij.ide.DataManager;
import com.intellij.openapi.Disposable;
import com.intellij.openapi.actionSystem.ActionManager;
import com.intellij.openapi.actionSystem.ActionPlaces;
import com.intellij.openapi.actionSystem.ActionUiKind;
import com.intellij.openapi.actionSystem.AnAction;
import com.intellij.openapi.actionSystem.DefaultActionGroup;
import com.intellij.openapi.actionSystem.Toggleable;
import com.intellij.openapi.actionSystem.impl.PresentationFactory;
import com.intellij.openapi.actionSystem.impl.Utils;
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
import java.util.LinkedHashMap;
import java.util.Map;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.ScheduledExecutorService;
import java.util.concurrent.TimeUnit;

public final class MenuService implements Disposable {
    private static final Logger LOG = Logger.getInstance(MenuService.class);
    private final Path path = Path.of(System.getenv("PORTHOLE_JETBRAINS_MENU_SOCKET"));
    private final ScheduledExecutorService worker = Executors.newScheduledThreadPool(2, MenuService::workerThread);
    private final ExecutorService reader = Executors.newSingleThreadExecutor(MenuService::workerThread);
    private volatile ServerSocketChannel server;
    private volatile SocketChannel connection;
    private volatile Session active;
    private volatile boolean disposed;

    private static final class Session {
        final SocketChannel socket;
        Map<MenuWire.Item, MenuWire.State> previous;

        Session(SocketChannel socket) {
            this.socket = socket;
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
                worker.scheduleWithFixedDelay(this::refresh, 0, 500, TimeUnit.MILLISECONDS);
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
        active = null;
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
                    || !version.isNumber() || !"1".equals(version.getAsString())) return;
            var session = new Session(socket);
            synchronized (this) {
                if (socket != connection) return;
                active = session;
            }
            for (JsonObject packet = readPacket(input); packet != null; packet = readPacket(input)) {
                MenuWire.Item item = MenuWire.invocation(packet);
                if (item != null) {
                    ApplicationManager.getApplication().invokeLater(() -> invoke(session, item), ModalityState.any());
                }
            }
        } catch (IOException | RuntimeException disconnected) {
            // The viewer can disconnect or replace this socket at any time.
        } finally {
            synchronized (this) {
                if (connection == socket) {
                    active = null;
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
        var result = new CompletableFuture<Map<MenuWire.Item, MenuWire.State>>();
        ApplicationManager.getApplication().invokeLater(() -> resolveStates(result), ModalityState.any());
        try {
            publish(session, result.get(2, TimeUnit.SECONDS));
        } catch (java.util.concurrent.TimeoutException busy) {
            // Keep the current menu while the IDE is busy or a modal dialog is active.
            result.cancel(false);
        } catch (java.util.concurrent.ExecutionException unavailable) {
            LOG.warn("Unable to update Porthole live menus", unavailable.getCause());
            close(session.socket);
        } catch (IOException disconnected) {
            close(session.socket);
        } catch (InterruptedException stopped) {
            Thread.currentThread().interrupt();
        }
    }

    private void resolveStates(CompletableFuture<Map<MenuWire.Item, MenuWire.State>> result) {
        if (result.isDone()) return;
        try {
            Component focus = currentFocus();
            if (focus == null || ModalityState.current() != ModalityState.nonModal()) {
                result.complete(Map.of());
                return;
            }
            var manager = ActionManager.getInstance();
            var actions = new LinkedHashMap<MenuWire.Item, AnAction>();
            var group = new DefaultActionGroup();
            for (MenuWire.Item item : MenuWire.ITEMS) {
                AnAction action = manager.getAction(item.action());
                if (action != null) {
                    actions.put(item, action);
                    group.add(action);
                }
            }
            var presentations = new PresentationFactory();
            var context = DataManager.getInstance().getDataContext(focus);
            Utils.expandActionGroupAsync(group, presentations, context, ActionPlaces.MAIN_MENU, ActionUiKind.MAIN_MENU, false)
                    .onSuccess(visible -> {
                        var states = new LinkedHashMap<MenuWire.Item, MenuWire.State>();
                        actions.forEach((item, action) -> {
                            var state = presentations.getPresentation(action);
                            states.put(item, new MenuWire.State(state.isEnabled(), visible.contains(action), Toggleable.isSelected(state)));
                        });
                        result.complete(states);
                    })
                    .onError(result::completeExceptionally);
        } catch (RuntimeException | LinkageError unavailable) {
            result.completeExceptionally(unavailable);
        }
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

    private void invoke(Session session, MenuWire.Item item) {
        if (disposed || session != active || !session.socket.isOpen()
                || ModalityState.current() != ModalityState.nonModal()) return;
        var manager = ActionManager.getInstance();
        AnAction action = manager.getAction(item.action());
        Component focus = currentFocus();
        if (action != null && focus != null) {
            manager.tryToExecute(action, null, focus, ActionPlaces.MAIN_MENU, true);
        }
    }

    private void publish(Session session, Map<MenuWire.Item, MenuWire.State> states) throws IOException {
        if (session != active) return;
        if (states.isEmpty() && session.previous != null) states = MenuWire.disabled(session.previous);
        JsonObject packet;
        if (session.previous == null) packet = MenuWire.snapshot(states);
        else {
            var changes = MenuWire.delta(session.previous, states);
            if (changes.isEmpty()) return;
            packet = MenuWire.deltaPacket(changes);
        }
        ByteBuffer bytes = StandardCharsets.UTF_8.encode(packet + "\n");
        while (bytes.hasRemaining()) session.socket.write(bytes);
        session.previous = states;
    }

    private static void close(java.nio.channels.Channel socket) {
        if (socket == null) return;
        try { socket.close(); } catch (IOException ignored) {}
    }

    @Override public synchronized void dispose() {
        disposed = true;
        active = null;
        close(connection);
        connection = null;
        close(server);
        reader.shutdownNow();
        worker.shutdownNow();
    }
}
