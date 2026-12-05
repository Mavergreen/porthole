package dev.mavergreen.porthole.menu;

import com.google.gson.JsonArray;
import com.google.gson.JsonObject;
import com.google.gson.JsonPrimitive;

import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

/** The Mac layout and the allowlist of actions the remote menu can invoke. */
public final class MenuWire {
    public record Item(int id, String action, String title, String key, String slot, boolean toggle) {}
    public record State(boolean enabled, boolean visible, boolean checked) {}

    static final State UNAVAILABLE = new State(false, true, false);
    public static final Item OPEN = new Item(1, "OpenFile", "Open…", "o", null, false);
    public static final Item SETTINGS = new Item(2, "ShowSettings", "Preferences…", ",", "settings", false);
    public static final Item CLOSE_EDITOR = new Item(3, "CloseEditor", "Close Editor", "w", null, false);
    public static final Item POWER_SAVE = new Item(4, "TogglePowerSave", "Power Save Mode", null, null, true);
    static final List<Item> ITEMS = List.of(OPEN, SETTINGS, CLOSE_EDITOR, POWER_SAVE);

    private MenuWire() {}

    public static JsonObject snapshot(Map<Item, State> states) {
        var root = new JsonArray();
        root.add(group(100, "File", "file", List.of(OPEN, SETTINGS, CLOSE_EDITOR), states));
        root.add(group(101, "Tools", null, List.of(POWER_SAVE), states));
        var packet = new JsonObject();
        packet.addProperty("t", "menu");
        packet.add("root", root);
        return packet;
    }

    public static JsonArray delta(Map<Item, State> previous, Map<Item, State> current) {
        var changes = new JsonArray();
        for (Item item : ITEMS) {
            State next = current.getOrDefault(item, UNAVAILABLE);
            if (!next.equals(previous.getOrDefault(item, UNAVAILABLE))) changes.add(state(item, next));
        }
        return changes;
    }

    public static Map<Item, State> disabled(Map<Item, State> states) {
        var disabled = new LinkedHashMap<Item, State>();
        states.forEach((item, state) -> disabled.put(item, new State(false, state.visible(), state.checked())));
        return disabled;
    }

    static JsonObject deltaPacket(JsonArray changes) {
        var packet = new JsonObject();
        packet.addProperty("t", "delta");
        packet.add("changes", changes);
        return packet;
    }

    public static Item invocation(JsonObject request) {
        if (!(request.get("t") instanceof JsonPrimitive type) || !type.isString()
                || !"invoke".equals(type.getAsString())) return null;
        if (!(request.get("id") instanceof JsonPrimitive id) || !id.isNumber()) return null;
        for (Item item : ITEMS) {
            if (Integer.toString(item.id()).equals(id.getAsString())) return item;
        }
        return null;
    }

    private static JsonObject group(int id, String title, String slot, List<Item> items, Map<Item, State> states) {
        var group = new JsonObject();
        group.addProperty("id", id);
        group.addProperty("role", "submenu");
        group.addProperty("label", title);
        if (slot != null) group.addProperty("slot", slot);
        var children = new JsonArray();
        for (Item item : items) {
            var node = state(item, states.getOrDefault(item, UNAVAILABLE));
            node.addProperty("role", item.toggle() ? "checkbox" : "item");
            node.addProperty("label", item.title());
            if (item.slot() != null) node.addProperty("slot", item.slot());
            if (item.key() != null) {
                var accel = new JsonObject();
                accel.addProperty("key", item.key());
                var mods = new JsonArray();
                mods.add("cmd");
                accel.add("mods", mods);
                node.add("accel", accel);
            }
            children.add(node);
        }
        group.add("children", children);
        return group;
    }

    private static JsonObject state(Item item, State state) {
        var node = new JsonObject();
        node.addProperty("id", item.id());
        node.addProperty("enabled", state.enabled());
        node.addProperty("visible", state.visible());
        if (item.toggle()) node.addProperty("checked", state.checked());
        return node;
    }
}
