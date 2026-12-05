import com.google.gson.JsonArray;
import com.google.gson.JsonObject;
import dev.mavergreen.porthole.menu.MenuWire;
import java.util.List;
import java.util.Map;

public final class MenuWireTest {
    private static void check(boolean condition, String description) {
        if (!condition) throw new AssertionError(description);
    }

    public static void main(String[] args) {
        var file = MenuWire.submenu(10, "File", "file", true);
        var prefs = MenuWire.item(2, "Preferences…", "settings", List.of("cmd"), ",",
                new MenuWire.State(true, true, null));
        var children = new JsonArray();
        children.add(prefs);
        file.add("children", children);
        var root = new JsonArray();
        root.add(file);
        var snapshot = MenuWire.snapshot(root, 1);
        check("menu".equals(snapshot.get("t").getAsString()), "snapshot uses the existing menu protocol");
        check(snapshot.get("revision").getAsInt() == 1, "snapshot can be acknowledged");
        check(file.get("refreshOnOpen").getAsBoolean(), "submenus request fresh children");
        check("settings".equals(prefs.get("slot").getAsString()), "Preferences belongs in the app menu");
        check(!prefs.has("checked"), "ordinary commands do not get checkmarks");
        check(MenuWire.subtree(10, children).get("id").getAsInt() == 10, "subtree identifies its parent");

        var checked = new MenuWire.State(true, true, true);
        var disabled = MenuWire.disabled(Map.of(4, checked));
        check(!disabled.get(4).enabled() && disabled.get(4).checked(), "dialogs preserve checkmarks");
        check(MenuWire.delta(Map.of(4, checked), disabled).size() == 1, "only changed actions are published");

        var request = new JsonObject();
        request.addProperty("id", 3);
        check(MenuWire.positiveInteger(request, "id") == 3, "numeric ID accepted");
        request.addProperty("id", "3");
        check(MenuWire.positiveInteger(request, "id") == 0, "string ID rejected");
        request.addProperty("id", 3.5);
        check(MenuWire.positiveInteger(request, "id") == 0, "fractional ID rejected");
        System.out.println("PASS JetBrains menu snapshot, lazy subtree, state delta, and ID validation");
    }
}
