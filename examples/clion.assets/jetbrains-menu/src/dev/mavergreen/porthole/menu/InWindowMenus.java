package dev.mavergreen.porthole.menu;

import javax.swing.JFrame;
import javax.swing.JMenuBar;
import javax.swing.JRootPane;
import javax.swing.SwingUtilities;
import javax.swing.Timer;
import java.awt.Component;
import java.awt.Container;
import java.awt.Window;
import java.util.Collections;
import java.util.IdentityHashMap;
import java.util.Map;
import java.util.Set;

/** Temporarily suppress the menu chrome in supported JetBrains project frames. */
final class InWindowMenus {
    private static final String WM_IMPL = "com.intellij.openapi.wm.impl.";
    private static final String HEADER = WM_IMPL + "customFrameDecorations.header.";
    private static final String TOOLBAR = WM_IMPL + "headertoolbar.";
    private static final String IDE_MENU_BAR = "com.intellij.platform.ide.menu.IdeJMenuBar";
    private static final String MENU_BUTTON = HEADER + "toolbar.MainMenuButtonKt$createMenuButton$button$1";

    private final Map<Component, Boolean> originalVisibility = new IdentityHashMap<>();
    // JetBrains can replace menu components or set their visibility again when the layout changes.
    private final Timer refresh = new Timer(200, event -> reconcile());

    /** Call on the EDT with the current native menu attachment state. */
    void setActive(boolean active) {
        if (!SwingUtilities.isEventDispatchThread()) {
            throw new IllegalStateException("JetBrains menus must be updated on the EDT");
        }
        if (active && "Linux".equals(System.getProperty("os.name"))) {
            if (!refresh.isRunning()) {
                reconcile();
                refresh.start();
            }
        } else {
            refresh.stop();
            originalVisibility.forEach(Component::setVisible);
            originalVisibility.clear();
        }
    }

    private void reconcile() {
        Set<Component> menus = Collections.newSetFromMap(new IdentityHashMap<>());
        for (Window window : Window.getWindows()) {
            if (window instanceof JFrame frame && frame.isShowing()
                    && (WM_IMPL + "IdeFrameImpl").equals(frame.getClass().getName())) {
                collectMenus(frame.getRootPane(), menus);
            }
        }
        originalVisibility.entrySet().removeIf(entry -> {
            if (menus.contains(entry.getKey())) return false;
            entry.getKey().setVisible(entry.getValue());
            return true;
        });
        for (Component menu : menus) {
            originalVisibility.putIfAbsent(menu, menu.isVisible());
            if (menu.isVisible()) menu.setVisible(false);
        }
    }

    private static void collectMenus(JRootPane root, Set<Component> menus) {
        if (root == null || !(WM_IMPL + "IdeRootPane").equals(root.getClass().getName())
                || Boolean.TRUE.equals(root.getClientProperty("ide.frame.full.screen"))) {
            // The floating full-screen menu can also contain the exit-full-screen button.
            return;
        }
        JMenuBar rootBar = root.getJMenuBar();
        if (rootBar != null) {
            if (!IDE_MENU_BAR.equals(rootBar.getClass().getName())) return;
            menus.add(rootBar);
        }

        // The vendor root pane installs the main toolbar and frame header directly in its layered pane.
        for (Component child : root.getLayeredPane().getComponents()) {
            switch (child.getClass().getName()) {
                case TOOLBAR + "MainToolbar", HEADER + "MenuFrameHeader",
                        HEADER + "toolbar.ToolbarFrameHeader" -> collectHeaderMenus(child, menus);
                default -> {}
            }
        }
    }

    private static void collectHeaderMenus(Component component, Set<Component> menus) {
        // Match vendor classes exactly. A generic Swing bar or action button may belong to another feature.
        switch (component.getClass().getName()) {
            case IDE_MENU_BAR, TOOLBAR + "MergedMainMenu", MENU_BUTTON -> menus.add(component);
            default -> {
                if (component instanceof Container container) {
                    for (Component child : container.getComponents()) collectHeaderMenus(child, menus);
                }
            }
        }
    }
}
