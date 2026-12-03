package dev.mavergreen.porthole;

import java.awt.Component;
import java.util.ArrayList;
import java.util.List;
import java.util.Objects;
import javax.swing.Icon;
import javax.swing.JOptionPane;
import javax.swing.UIManager;

/** Matches only the terminal JOptionPane option and input factories. */
public final class SwingUi {
    private static String label(Object value) {
        if (value == null || value instanceof Component || value instanceof Icon) return null;
        String label = value.toString();
        return NativeUi.supported(label) && !label.isEmpty() && !label.regionMatches(true, 0, "<html", 0, 5)
            ? label : null;
    }

    private static String message(Object value) {
        if (value == null) return "";
        if (!(value instanceof Object[])) return label(value);
        List<String> lines = new ArrayList<String>();
        for (Object member : (Object[])value) {
            String line = member instanceof Object[] ? null : message(member);
            if (line == null) return null;
            lines.add(line);
        }
        return String.join("\n", lines);
    }

    static String button(String id, String fallback) {
        String label = UIManager.getString("OptionPane." + id + "ButtonText");
        return label == null || label.isEmpty() ? fallback : label;
    }

    private static int selected(Object[] choices, Object initial, int fallback) {
        for (int i = 0; i < choices.length; i++) if (Objects.equals(choices[i], initial)) return i;
        return fallback;
    }

    private static List<String> labels(Object[] values, int limit) {
        if (values.length == 0 || values.length > limit) return null;
        List<String> names = new ArrayList<String>();
        for (Object value : values) {
            String name = label(value);
            if (name == null) return null;
            names.add(name);
        }
        return names;
    }

    public static Integer option(Component parent, Object content, String title, int type, int messageType,
                                 Icon icon, Object[] custom, Object initial) {
        if (icon != null || messageType < JOptionPane.PLAIN_MESSAGE ||
            messageType > JOptionPane.QUESTION_MESSAGE) return null;
        String message = message(content);
        if (message == null) return null;
        List<String> actions = new ArrayList<String>();
        if (custom == null) {
            switch (type) {
                case JOptionPane.DEFAULT_OPTION:
                    actions.add(NativeUi.action("0", button("ok", "OK"), true, false));
                    break;
                case JOptionPane.YES_NO_OPTION:
                case JOptionPane.YES_NO_CANCEL_OPTION:
                    actions.add(NativeUi.action("0", button("yes", "Yes"), true, false));
                    actions.add(NativeUi.action("1", button("no", "No"), false, false));
                    if (type == JOptionPane.YES_NO_CANCEL_OPTION) {
                        actions.add(NativeUi.action("2", button("cancel", "Cancel"), false, false));
                    }
                    break;
                case JOptionPane.OK_CANCEL_OPTION:
                    actions.add(NativeUi.action("0", button("ok", "OK"), true, false));
                    actions.add(NativeUi.action("2", button("cancel", "Cancel"), false, false));
                    break;
                default:
                    return null;
            }
        } else {
            List<String> names = labels(custom, 3);
            if (names == null) return null;
            int chosen = selected(custom, initial, -1);
            for (int i = 0; i < names.size(); i++) {
                actions.add(NativeUi.action(String.valueOf(i), names.get(i), i == chosen, false));
            }
        }
        NativeUi.Result result = NativeUi.onSwingLoop(NativeUi.request(title, message, NativeUi.owner(parent), null, actions));
        if (result == null) return null;
        return NativeUi.index(result.action, custom == null ? 3 : custom.length);
    }

    public static Object[] input(Component parent, Object content, String title, int messageType,
                                 Icon icon, Object[] choices, Object initial) {
        if (icon != null || messageType < JOptionPane.PLAIN_MESSAGE ||
            messageType > JOptionPane.QUESTION_MESSAGE) return null;
        String message = message(content);
        if (message == null) return null;
        String field;
        if (choices == null) {
            String value = initial == null ? "" : initial.toString();
            if (!NativeUi.supported(value)) return null;
            field = NativeUi.textField(value);
        } else {
            List<String> names = labels(choices, 128);
            if (names == null) return null;
            field = NativeUi.choiceField(names, selected(choices, initial, 0));
        }
        List<String> actions = NativeUi.okayCancel(button("ok", "OK"), button("cancel", "Cancel"));
        NativeUi.Result result = NativeUi.onSwingLoop(NativeUi.request(title, message, NativeUi.owner(parent), field, actions));
        if (result == null) return null;
        Object value = null;
        if ("ok".equals(result.action)) {
            if (choices == null) value = result.value;
            else {
                int row = NativeUi.index(result.value, choices.length);
                if (row >= 0) value = choices[row];
            }
        }
        return new Object[] {value};
    }

    public static Integer intellij(Component parent, String content, String title, String[] options,
                                   int selected, Icon icon) {
        // Project-owned and customized message service overloads retain their own lifecycle.
        if (icon != null || options == null || selected < -1 || selected >= options.length) return null;
        String message = message(content);
        List<String> labels = labels(options, 3);
        if (message == null || labels == null || labels.stream().anyMatch(label -> label.contains("&"))) return null;
        List<String> actions = new ArrayList<String>();
        for (int i = 0; i < labels.size(); i++) {
            actions.add(NativeUi.action(String.valueOf(i), labels.get(i), i == selected, false));
        }
        NativeUi.Result result = NativeUi.onSwingLoop(NativeUi.request(title, message, NativeUi.owner(parent), null, actions));
        return result == null ? null : NativeUi.index(result.action, options.length);
    }

    private SwingUi() { }
}
