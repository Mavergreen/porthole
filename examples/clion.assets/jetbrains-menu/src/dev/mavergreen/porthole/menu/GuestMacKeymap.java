package dev.mavergreen.porthole.menu;

import com.intellij.openapi.diagnostic.Logger;
import com.intellij.openapi.keymap.Keymap;
import com.intellij.openapi.keymap.KeymapManager;
import com.intellij.openapi.keymap.ex.KeymapManagerEx;

import java.util.Set;

/** Owns an optional keymap change for one connected viewer, on the EDT. */
final class GuestMacKeymap {
    private static final Logger LOG = Logger.getInstance(GuestMacKeymap.class);
    private static final Set<String> STOCK_LINUX = Set.of(KeymapManager.DEFAULT_IDEA_KEYMAP,
        KeymapManager.X_WINDOW_KEYMAP, KeymapManager.GNOME_KEYMAP, KeymapManager.KDE_KEYMAP);
    private boolean attempted;
    private KeymapManagerEx manager;
    private Keymap mac;
    private Keymap previous;

    void activate() {
        if (attempted) return;
        attempted = true;
        try {
            if (!(KeymapManager.getInstance() instanceof KeymapManagerEx available)) return;
            mac = available.getKeymap(KeymapManager.MAC_OS_X_10_5_PLUS_KEYMAP);
            if (mac == null) return;
            manager = available;
            Keymap current = manager.getActiveKeymap();
            if (STOCK_LINUX.contains(current.getName())) {
                manager.setActiveKeymap(mac);
                previous = current;
            }
        } catch (RuntimeException | LinkageError unavailable) {
            manager = null;
            LOG.warn("Porthole could not select the bundled Mac keymap", unavailable);
        }
    }

    boolean active() {
        if (manager == null) return false;
        for (Keymap current = manager.getActiveKeymap(); current != null; current = current.getParent()) {
            if (current == mac) return true;
        }
        return false;
    }

    void restore() {
        if (manager == null || previous == null || manager.getActiveKeymap() != mac) return;
        manager.setActiveKeymap(previous);
        previous = null;
    }
}
