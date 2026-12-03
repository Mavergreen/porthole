package dev.mavergreen.porthole;

import java.lang.reflect.Field;
import java.lang.reflect.Method;
import java.util.ArrayList;
import java.util.List;
import java.util.Optional;

/** Reflect on registered standard JavaFX shapes so the agent still works without JavaFX. */
public final class JavaFxUi {
    private static final String CONTROLS = "javafx.scene.control.";
    private static final String[] HANDLERS = {"getOnShowing", "getOnShown", "getOnHiding", "getOnHidden", "getOnCloseRequest"};

    private static Class<?> type(Object dialog, String name) throws ClassNotFoundException {
        return Class.forName(name, false, dialog.getClass().getClassLoader());
    }

    private static Object get(Object object, String name) throws ReflectiveOperationException {
        return object.getClass().getMethod(name).invoke(object);
    }

    private static Object field(Object object, String name) throws ReflectiveOperationException {
        Field field = object.getClass().getDeclaredField(name);
        field.setAccessible(true);
        return field.get(object);
    }

    private static boolean hasHandler(Object dialog) throws ReflectiveOperationException {
        for (String getter : HANDLERS) if (get(dialog, getter) != null) return true;
        return false;
    }

    private static NativeUi.Result nested(Object dialog, String request) throws ReflectiveOperationException {
        Class<?> platform = type(dialog, "javafx.application.Platform");
        Class<?> toolkit = type(dialog, "com.sun.javafx.tk.Toolkit");
        if (!(Boolean)platform.getMethod("isFxApplicationThread").invoke(null)
            || !(Boolean)toolkit.getMethod("canStartNestedEventLoop").invoke(toolkit.getMethod("getToolkit").invoke(null))) {
            return null;
        }
        Method runLater = platform.getMethod("runLater", Runnable.class);
        Method enter = platform.getMethod("enterNestedEventLoop", Object.class);
        Method exit = platform.getMethod("exitNestedEventLoop", Object.class, Object.class);
        Object key = new Object();
        Thread worker = new Thread(() -> {
            NativeUi.Result result = NativeUi.run(request);
            try {
                runLater.invoke(null, (Runnable)() -> {
                    try {
                        exit.invoke(null, key, result);
                    } catch (ReflectiveOperationException shutdown) {
                        // The event loop has already shut down.
                    }
                });
            } catch (ReflectiveOperationException shutdown) {
                // The application has already stopped JavaFX.
            }
        }, "Porthole JavaFX dialog");
        worker.setDaemon(true);
        worker.start();
        try {
            return (NativeUi.Result)enter.invoke(null, key);
        } catch (ReflectiveOperationException | RuntimeException unavailableAfterDispatch) {
            return new NativeUi.Result(null, null);
        }
    }

    public static Optional<?> present(Object dialog) {
        if ("0".equals(System.getenv("PORTHOLE_NATIVE_UI"))) return null;
        boolean dispatched = false;
        try {
            String name = dialog.getClass().getName();
            boolean alert = name.equals(CONTROLS + "Alert");
            boolean choice = name.equals(CONTROLS + "ChoiceDialog");
            boolean input = name.equals(CONTROLS + "TextInputDialog");
            if ((!alert && !choice && !input) || hasHandler(dialog) || get(dialog, "getOwner") != null
                || !"APPLICATION_MODAL".equals(String.valueOf(get(dialog, "getModality")))
                || (Boolean)get(dialog, "isShowing")) return null;
            Object pane = get(dialog, "getDialogPane");
            if (!pane.getClass().getName().equals(CONTROLS + "DialogPane") || get(pane, "getHeader") != null
                || get(pane, "getExpandableContent") != null || get(pane, "getGraphic") != null) return null;
            Object content = get(pane, "getContent");
            Object converter = get(dialog, "getResultConverter");
            if (alert && (content != null || converter != null)) return null;
            if (!alert && (content != field(dialog, "grid") ||
                    ((List<?>)get(content, "getChildren")).size() != 2 || converter == null ||
                    !converter.getClass().getName().startsWith(name + "$$Lambda"))) return null;

            Class<?> buttonType = type(dialog, CONTROLS + "ButtonType");
            Class<?> type = type(dialog, CONTROLS + "Dialog");
            List<?> buttons = new ArrayList<Object>((List<?>)get(pane, "getButtonTypes"));
            if (buttons.isEmpty() || buttons.size() > 3) return null;
            List<String> actions = new ArrayList<String>();
            boolean cancellable = false;
            for (int i = 0; i < buttons.size(); i++) {
                Object button = buttons.get(i);
                Object data = get(button, "getButtonData");
                String label = (String)get(button, "getText");
                if (!NativeUi.supported(label) || label.isEmpty()) return null;
                Object buttonNode = pane.getClass().getMethod("lookupButton", buttonType).invoke(pane, button);
                if (!buttonNode.getClass().getName().equals(CONTROLS + "Button")
                    || (Boolean)get(buttonNode, "isDisabled")) return null;
                boolean cancel = (Boolean)get(data, "isCancelButton");
                boolean selected = (Boolean)get(buttonNode, "isDefaultButton");
                if (cancel && cancellable) return null;
                cancellable |= cancel;
                actions.add(NativeUi.action(String.valueOf(i), label, selected, cancel));
            }
            if (!cancellable && buttons.size() != 1) return null;

            String field = null;
            Object editor = null;
            List<?> choices = null;
            if (choice) {
                editor = field(dialog, "comboBox");
                Object display = get(editor, "getConverter");
                if (display == null || !display.getClass().getName().startsWith(CONTROLS + "ComboBox$")
                    || get(editor, "getCellFactory") != null || get(editor, "getButtonCell") != null) return null;
                choices = new ArrayList<Object>((List<?>)get(dialog, "getItems"));
                if (choices.isEmpty() || choices.size() > 128) return null;
                int selected = choices.indexOf(get(dialog, "getSelectedItem"));
                if (selected < 0) return null;
                List<String> labels = new ArrayList<String>();
                for (Object entry : choices) {
                    String label = entry == null ? null : entry.toString();
                    if (!NativeUi.supported(label) || label.isEmpty()) return null;
                    labels.add(label);
                }
                field = NativeUi.choiceField(labels, selected);
            } else if (input) {
                editor = get(dialog, "getEditor");
                if (get(editor, "getTextFormatter") != null) return null;
                String text = (String)get(editor, "getText");
                if (!NativeUi.supported(text)) return null;
                field = NativeUi.textField(text);
            }
            String title = (String)get(dialog, "getTitle");
            String header = (String)get(dialog, "getHeaderText");
            String message = (String)get(dialog, "getContentText");
            if (message == null) message = "";
            if (header != null && !header.isEmpty()) message = message.isEmpty() ? header : header + "\n\n" + message;
            String request = NativeUi.request(title, message, null, field, actions);
            if (request == null) return null;

            Method complete = type.getDeclaredMethod("setResultAndClose", buttonType, boolean.class);
            complete.setAccessible(true);
            NativeUi.Result reply = nested(dialog, request);
            if (reply == null) return null;
            dispatched = true;
            int action = NativeUi.index(reply.action, buttons.size());
            if (action < 0) {
                type.getMethod("close").invoke(dialog);
                return Optional.ofNullable(get(dialog, "getResult"));
            }
            if (choice) {
                int selected = NativeUi.index(reply.value, choices.size());
                if (selected < 0) return Optional.empty();
                Object model = get(editor, "getSelectionModel");
                type(dialog, CONTROLS + "SelectionModel").getMethod("select", int.class).invoke(model, selected);
            } else if (input) {
                editor.getClass().getMethod("setText", String.class).invoke(editor, reply.value);
            }
            complete.invoke(dialog, buttons.get(action), true);
            return Optional.ofNullable(get(dialog, "getResult"));
        } catch (ReflectiveOperationException | RuntimeException unsupported) {
            return dispatched ? Optional.empty() : null;
        }
    }

    private JavaFxUi() { }
}
