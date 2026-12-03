package com.intellij.openapi.ui;

import java.awt.Component;
import javax.swing.Icon;

/** Public message shape from IntelliJ's component-owned overload. */
public final class Messages {
    public static int showDialog(Component parent, String message, String title, String[] options,
                                 int selected, Icon icon) {
        return 37;
    }
}
