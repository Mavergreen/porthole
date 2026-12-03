package dev.mavergreen.porthole;

import java.awt.Component;
import java.awt.EventQueue;
import java.awt.SecondaryLoop;
import java.awt.Toolkit;
import java.awt.Window;
import java.io.BufferedReader;
import java.io.File;
import java.io.InputStreamReader;
import java.io.OutputStream;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Base64;
import java.util.List;

/** Bootstrap-safe wire adapter. No GUI objects leave the originating toolkit. */
public final class NativeUi {
    private static final Result CANCELLED = new Result(null, null);

    static final class Result {
        final String action;
        final String value;

        Result(String action, String value) {
            this.action = action;
            this.value = value;
        }
    }

    static boolean supported(String text) {
        return text != null && text.length() <= 4096;
    }

    private static String quote(String value) {
        return ChooserBridge.quote(value);
    }

    static String action(String id, String label, boolean initial, boolean cancel) {
        return "{\"id\":" + quote(id) + ",\"label\":" + quote(label)
            + ",\"default\":" + initial + ",\"cancel\":" + cancel + "}";
    }

    static String request(String title, String message, String owner, String field, List<String> actions) {
        if (title == null || title.isEmpty()) title = " ";
        if (!supported(title) || !supported(message)) return null;
        return "{\"kind\":" + quote(field == null ? "alert" : "form")
            + ",\"scope\":" + quote(owner == null ? "application" : "window")
            + (owner == null ? "" : ",\"owner\":" + quote(owner))
            + ",\"title\":" + quote(title) + ",\"message\":" + quote(message)
            + ",\"fields\":[" + (field == null ? "" : field) + "],\"actions\":["
            + String.join(",", actions) + "]}";
    }

    static String textField(String initial) {
        return "{\"id\":\"text\",\"label\":\"Text\",\"type\":\"text\",\"initial\":" + quote(initial) + "}";
    }

    static String choiceField(List<String> labels, int initial) {
        List<String> options = new ArrayList<String>();
        for (int i = 0; i < labels.size(); i++) {
            options.add("{\"id\":" + quote(String.valueOf(i)) + ",\"label\":" + quote(labels.get(i)) + "}");
        }
        return "{\"id\":\"selection\",\"label\":\"Selection\",\"type\":\"choice\",\"initial\":"
            + quote(String.valueOf(initial)) + ",\"options\":[" + String.join(",", options) + "]}";
    }

    static String owner(Component component) {
        Component current = component;
        while (current != null && !(current instanceof Window)) current = current.getParent();
        if (current == null || !current.isShowing()) return null;
        try {
            Class<?> awt = Class.forName("sun.awt.AWTAccessor");
            Object accessor = awt.getMethod("getComponentAccessor").invoke(null);
            Class<?> componentAccessor = Class.forName("sun.awt.AWTAccessor$ComponentAccessor");
            Object peer = componentAccessor.getMethod("getPeer", Component.class).invoke(accessor, current);
            Class<?> window = Class.forName("sun.awt.X11.XBaseWindow");
            if (!window.isInstance(peer)) return null;
            long xid = (Long)window.getMethod("getWindow").invoke(peer);
            return xid > 0 ? "x11:" + Long.toHexString(xid) : null;
        } catch (ReflectiveOperationException | RuntimeException unsupported) {
            return null;
        }
    }

    private static String decoder() {
        String path = System.getenv("PORTHOLE_NATIVE_UI_CLI");
        return path == null ? "/usr/local/lib/porthole-command-adapters/native_ui_cli.py" : path;
    }

    static Result run(String json) {
        if (json == null || "0".equals(System.getenv("PORTHOLE_NATIVE_UI"))) return null;
        File bridge = new File(decoder());
        if (!bridge.isFile()) return null;
        Process process;
        try {
            process = new ProcessBuilder("python3", bridge.getPath(), "--java-reply")
                .redirectError(new File("/dev/null")).start();
        } catch (Exception unavailable) {
            return null;
        }
        try {
            try (OutputStream input = process.getOutputStream()) {
                input.write((json + "\n").getBytes(StandardCharsets.UTF_8));
            }
            try (BufferedReader reader = new BufferedReader(
                    new InputStreamReader(process.getInputStream(), StandardCharsets.UTF_8))) {
                String outcome = reader.readLine();
                if ("unavailable".equals(outcome)) return null;
                if (!"accepted".equals(outcome)) return CANCELLED;
                String action = reader.readLine();
                String encoded = reader.readLine();
                if (action == null || encoded == null || encoded.length() > 24576 || process.waitFor() != 0) {
                    return CANCELLED;
                }
                String value = new String(Base64.getDecoder().decode(encoded), StandardCharsets.UTF_8);
                return new Result(action, value);
            }
        } catch (InterruptedException cancellation) {
            Thread.currentThread().interrupt();
            return CANCELLED;
        } catch (Exception unknownOutcome) {
            return CANCELLED;
        } finally {
            process.destroy();
        }
    }

    static Result onSwingLoop(String json) {
        if (json == null) return null;
        if (!EventQueue.isDispatchThread()) return run(json);
        SecondaryLoop loop = Toolkit.getDefaultToolkit().getSystemEventQueue().createSecondaryLoop();
        Result[] result = {CANCELLED};
        Thread worker = new Thread(() -> {
            try {
                result[0] = run(json);
            } finally {
                EventQueue.invokeLater(loop::exit);
            }
        }, "Porthole native dialog");
        worker.setDaemon(true);
        worker.start();
        return loop.enter() ? result[0] : CANCELLED;
    }

    static int index(String id, int length) {
        if (id != null) {
            for (int i = 0; i < length; i++) if (id.equals(String.valueOf(i))) return i;
        }
        return -1;
    }

    static List<String> okayCancel(String okay, String cancel) {
        return Arrays.asList(action("ok", okay, true, false), action("cancel", cancel, false, true));
    }

    private NativeUi() { }
}
