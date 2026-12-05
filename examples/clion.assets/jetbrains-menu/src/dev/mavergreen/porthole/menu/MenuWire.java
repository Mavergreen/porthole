package dev.mavergreen.porthole.menu;

import com.google.gson.JsonArray;
import com.google.gson.JsonObject;
import com.google.gson.JsonPrimitive;

import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

public final class MenuWire {
    public record State(boolean enabled, boolean visible, Boolean checked) {}

    private MenuWire() {}

    public static JsonObject snapshot(JsonArray root, int revision) {
        var packet = new JsonObject();
        packet.addProperty("t", "menu");
        packet.addProperty("revision", revision);
        packet.add("root", root);
        return packet;
    }

    public static JsonObject subtree(int id, JsonArray children) {
        var packet = new JsonObject();
        packet.addProperty("t", "subtree");
        packet.addProperty("id", id);
        packet.add("children", children);
        return packet;
    }

    public static JsonObject submenu(int id, String title, String slot, boolean refresh) {
        var node = node(id, "submenu", title, slot);
        if (refresh) {
            node.addProperty("lazy", true);
            node.addProperty("refreshOnOpen", true);
        }
        return node;
    }

    public static JsonObject item(int id, String title, String slot, List<String> mods, String key, State state) {
        var node = node(id, state.checked() == null ? "item" : "checkbox", title, slot);
        addState(node, state);
        if (key != null) {
            var accel = new JsonObject();
            accel.addProperty("key", key);
            var modifiers = new JsonArray();
            mods.forEach(modifiers::add);
            accel.add("mods", modifiers);
            node.add("accel", accel);
        }
        return node;
    }

    static JsonObject node(int id, String role, String title, String slot) {
        var node = new JsonObject();
        node.addProperty("id", id);
        node.addProperty("role", role);
        if (title != null) node.addProperty("label", title);
        if (slot != null) node.addProperty("slot", slot);
        return node;
    }

    static void addState(JsonObject node, State state) {
        node.addProperty("enabled", state.enabled());
        node.addProperty("visible", state.visible());
        if (state.checked() != null) node.addProperty("checked", state.checked());
    }

    public static JsonArray delta(Map<Integer, State> previous, Map<Integer, State> current) {
        var changes = new JsonArray();
        current.forEach((id, state) -> {
            if (state.equals(previous.get(id))) return;
            var node = new JsonObject();
            node.addProperty("id", id);
            addState(node, state);
            changes.add(node);
        });
        return changes;
    }

    public static Map<Integer, State> disabled(Map<Integer, State> states) {
        var disabled = new LinkedHashMap<Integer, State>();
        states.forEach((id, state) -> disabled.put(id, new State(false, state.visible(), state.checked())));
        return disabled;
    }

    static JsonObject deltaPacket(JsonArray changes) {
        var packet = new JsonObject();
        packet.addProperty("t", "delta");
        packet.add("changes", changes);
        return packet;
    }

    public static int positiveInteger(JsonObject packet, String key) {
        if (!(packet.get(key) instanceof JsonPrimitive value) || !value.isNumber()) return 0;
        try {
            int number = Integer.parseInt(value.getAsString());
            return Math.max(0, number);
        } catch (NumberFormatException invalid) {
            return 0;
        }
    }
}
