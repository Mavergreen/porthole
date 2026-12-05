import com.google.gson.JsonObject;
import dev.mavergreen.porthole.menu.MenuWire;

import java.util.Map;

public final class MenuWireTest {
    private static void check(boolean condition, String description) {
        if (!condition) throw new AssertionError(description);
    }

    public static void main(String[] args) {
        var disabled = new MenuWire.State(false, true, false);
        var checked = new MenuWire.State(true, true, true);
        var opening = new MenuWire.State(true, true, false);
        var states = Map.of(MenuWire.OPEN, opening, MenuWire.CLOSE_EDITOR, disabled, MenuWire.POWER_SAVE, checked);
        var snapshot = MenuWire.snapshot(states);
        check("menu".equals(snapshot.get("t").getAsString()), "snapshot uses the existing menu protocol");
        var fileItems = snapshot.getAsJsonArray("root").get(0).getAsJsonObject().getAsJsonArray("children");
        var open = fileItems.get(0).getAsJsonObject();
        check("o".equals(open.getAsJsonObject("accel").get("key").getAsString()), "Open has a Mac shortcut");
        check(!fileItems.get(2).getAsJsonObject().get("enabled").getAsBoolean(), "Close Editor reflects IDE state");
        var toggle = snapshot.getAsJsonArray("root").get(1).getAsJsonObject()
                .getAsJsonArray("children").get(0).getAsJsonObject();
        check(toggle.get("checked").getAsBoolean(), "Power Save Mode reflects IDE state");

        var changes = MenuWire.delta(states, Map.of(MenuWire.OPEN, opening, MenuWire.CLOSE_EDITOR, opening, MenuWire.POWER_SAVE, checked));
        check(changes.size() == 1, "only changed actions are published");
        check(changes.get(0).getAsJsonObject().get("id").getAsInt() == MenuWire.CLOSE_EDITOR.id(), "delta has stable ID");

        var modal = MenuWire.disabled(states).get(MenuWire.POWER_SAVE);
        check(!modal.enabled(), "a dialog disables actions");
        check(modal.checked(), "a dialog preserves the Power Save checkmark");

        var request = new JsonObject();
        request.addProperty("t", "invoke");
        request.addProperty("id", MenuWire.OPEN.id());
        check(MenuWire.invocation(request) == MenuWire.OPEN, "known ID resolves to Open");
        request.addProperty("id", "1");
        check(MenuWire.invocation(request) == null, "string ID is rejected");
        request.addProperty("id", 254);
        check(MenuWire.invocation(request) == null, "unknown ID is rejected");
        System.out.println("PASS JetBrains menu snapshot, state delta, and action allowlist");
    }
}
