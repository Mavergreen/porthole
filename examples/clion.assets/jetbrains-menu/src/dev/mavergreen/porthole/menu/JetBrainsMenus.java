package dev.mavergreen.porthole.menu;

import com.google.gson.JsonArray;
import com.google.gson.JsonObject;
import com.intellij.ide.DataManager;
import com.intellij.openapi.actionSystem.ActionGroup;
import com.intellij.openapi.actionSystem.ActionManager;
import com.intellij.openapi.actionSystem.ActionPlaces;
import com.intellij.openapi.actionSystem.ActionUiKind;
import com.intellij.openapi.actionSystem.AnAction;
import com.intellij.openapi.actionSystem.DataContext;
import com.intellij.openapi.actionSystem.DefaultActionGroup;
import com.intellij.openapi.actionSystem.KeyboardShortcut;
import com.intellij.openapi.actionSystem.Presentation;
import com.intellij.openapi.actionSystem.Separator;
import com.intellij.openapi.actionSystem.Toggleable;
import com.intellij.openapi.actionSystem.impl.PresentationFactory;
import com.intellij.openapi.actionSystem.impl.Utils;
import com.intellij.openapi.keymap.KeymapManager;

import javax.swing.KeyStroke;
import javax.swing.SwingUtilities;
import java.awt.Component;
import java.awt.Window;
import java.awt.event.InputEvent;
import java.awt.event.KeyEvent;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.concurrent.CompletableFuture;
import java.util.function.Consumer;

/** EDT-owned action graph. Only commands published to the current viewer can be invoked. */
final class JetBrainsMenus {
    private static final String FILE = "FileMenu";
    private static final String EDIT = "EditMenu";
    private static final String SETTINGS = "ShowSettings";
    private static final Map<String, String> MAC_KEYS = Map.of(
            "OpenFile", "o", SETTINGS, ",", "CloseEditor", "w", "SaveAll", "s",
            "Find", "f", "Replace", "r", "FindInPath", "f", "ReplaceInPath", "r");
    private static final Set<String> SEARCH_IN_FILES = Set.of("FindInPath", "ReplaceInPath");

    private record Key(Object action, int occurrence) {}
    private record Target(int id, AnAction action, String actionId, boolean group) {}
    private record Shortcut(List<String> mods, String key) {}
    record Snapshot(JsonObject packet, List<Integer> groups) {}

    private final Map<Integer, Map<Key, Target>> children = new HashMap<>();
    private final Map<Integer, Target> targets = new HashMap<>();
    private final Map<String, Integer> standaloneIds = new HashMap<>();
    private Window frame;
    private int nextId = 100;

    boolean frameChanged(Component focus) {
        return frame != frameFor(focus);
    }

    private static Window frameFor(Component focus) {
        return focus instanceof Window window ? window : SwingUtilities.getWindowAncestor(focus);
    }

    void snapshot(Component focus, int revision, CompletableFuture<Snapshot> result) {
        Window owningFrame = frameFor(focus);
        var manager = ActionManager.getInstance();
        if (!(manager.getAction("MainMenu") instanceof ActionGroup main)) {
            result.completeExceptionally(new IllegalStateException("JetBrains MainMenu action group is unavailable"));
            return;
        }
        DataContext context = DataManager.getInstance().getDataContext(focus);
        expand(main, context, result, (actions, presentations) -> {
            var root = new JsonArray();
            var groups = new ArrayList<Integer>();
            var topNodes = new LinkedHashMap<String, JsonObject>();
            var topTargets = new LinkedHashMap<String, Target>();
            for (var entry : reconcile(0, actions, presentations).entrySet()) {
                Target target = entry.getValue();
                if (!target.group()) continue;
                var presentation = presentations.getPresentation(target.action());
                if (presentation.getText() == null) continue;
                String slot = switch (id(target)) {
                    case FILE -> "file";
                    case EDIT -> "replace-edit";
                    case "HelpMenu" -> "help";
                    default -> null;
                };
                String title = "WindowMenu".equals(target.actionId()) ? "IDE Window" : presentation.getText();
                var node = MenuWire.submenu(target.id(), title, slot, true);
                root.add(node);
                groups.add(target.id());
                if (target.actionId() != null) {
                    topNodes.put(target.actionId(), node);
                    topTargets.put(target.actionId(), target);
                }
            }
            Target file = topTargets.get(FILE);
            Target edit = topTargets.get(EDIT);
            if (file == null || edit == null || groups.size() < 3) {
                result.completeExceptionally(new IllegalStateException("JetBrains did not expose the main menu"));
                return;
            }
            expand((ActionGroup) file.action(), context, result, (entries, factory) -> {
                topNodes.get(FILE).add("children", render(file, entries, factory, true));
                groups.remove(Integer.valueOf(file.id()));
                expand((ActionGroup) edit.action(), context, result, (editEntries, editFactory) -> {
                    JsonArray editChildren = render(edit, editEntries, editFactory, false);
                    topNodes.get(EDIT).add("children", editChildren);
                    groups.remove(Integer.valueOf(edit.id()));
                    expandFindMenu(editChildren, context, result, () -> {
                        frame = owningFrame;
                        result.complete(new Snapshot(MenuWire.snapshot(root, revision), groups));
                    });
                });
            });
        });
    }

    // Install the Mac Find shortcuts immediately, including before the first menu open.
    private void expandFindMenu(JsonArray siblings, DataContext context, CompletableFuture<?> result, Runnable done) {
        for (var entry : siblings) {
            JsonObject node = entry.getAsJsonObject();
            Target target = targets.get(MenuWire.positiveInteger(node, "id"));
            if (target == null || !target.group() || !"FindMenuGroup".equals(target.actionId())) continue;
            expand((ActionGroup) target.action(), context, result, (actions, factory) -> {
                node.add("children", render(target, actions, factory, false));
                done.run();
            });
            return;
        }
        done.run();
    }

    void populate(int id, Component focus, CompletableFuture<JsonObject> result) {
        Target target = targets.get(id);
        if (target == null || !target.group()) {
            result.complete(null);
            return;
        }
        var context = DataManager.getInstance().getDataContext(focus);
        expand((ActionGroup) target.action(), context, result, (actions, presentations) ->
                result.complete(MenuWire.subtree(id, render(target, actions, presentations, false))));
    }

    void shortcutStates(Component focus, CompletableFuture<Map<Integer, MenuWire.State>> result) {
        var group = new DefaultActionGroup();
        var commands = new LinkedHashMap<Integer, AnAction>();
        standaloneIds.values().forEach(id -> {
            Target target = targets.get(id);
            if (target != null) {
                commands.put(id, target.action());
                group.add(target.action());
            }
        });
        if (commands.isEmpty()) {
            result.complete(Map.of());
            return;
        }
        var context = DataManager.getInstance().getDataContext(focus);
        expand(group, context, result, (actions, factory) -> {
            var states = new LinkedHashMap<Integer, MenuWire.State>();
            commands.forEach((id, action) -> states.put(id, state(action, factory.getPresentation(action))));
            result.complete(states);
        });
    }

    void invoke(int id, Component focus) {
        Target target = targets.get(id);
        if (target != null && !target.group() && !(target.action() instanceof Separator)) {
            ActionManager.getInstance().tryToExecute(target.action(), null, focus, ActionPlaces.MAIN_MENU, true);
        }
    }

    private interface Expanded {
        void accept(List<? extends AnAction> actions, PresentationFactory presentations);
    }

    private static void expand(ActionGroup group, DataContext context, CompletableFuture<?> result, Expanded callback) {
        var presentations = new PresentationFactory();
        Utils.expandActionGroupAsync(group, presentations, context, ActionPlaces.MAIN_MENU, ActionUiKind.MAIN_MENU, false)
                .onSuccess(actions -> SwingUtilities.invokeLater(() -> {
                    if (result.isDone()) return;
                    try {
                        callback.accept(actions, presentations);
                    } catch (RuntimeException | LinkageError failure) {
                        result.completeExceptionally(failure);
                    }
                }))
                .onError(result::completeExceptionally);
    }

    private JsonArray render(Target parent, List<? extends AnAction> entries, PresentationFactory presentations,
                             boolean initial) {
        var actions = new ArrayList<AnAction>();
        var manager = ActionManager.getInstance();
        boolean file = FILE.equals(parent.actionId());
        for (AnAction action : entries) {
            String id = manager.getId(action);
            if (SETTINGS.equals(id) || "Exit".equals(id)) continue;
            actions.add(action);
        }
        if (file) {
            appendIfMissing(actions, manager, "OpenFile");
            appendIfMissing(actions, manager, "CloseEditor");
        }
        var nodes = new JsonArray();
        // The viewer relocates this snapshot item to its App menu. It survives File subtree replacement.
        if (file && initial) {
            AnAction prefs = manager.getAction(SETTINGS);
            if (prefs != null) {
                int id = standaloneIds.computeIfAbsent(SETTINGS, ignored -> nextId++);
                targets.put(id, new Target(id, prefs, SETTINGS, false));
                nodes.add(MenuWire.item(id, "Preferences…", "settings", List.of("cmd"), ",",
                        new MenuWire.State(true, true, null)));
            }
        }
        for (Target target : reconcile(parent.id(), actions, presentations).values()) {
            Presentation presentation = presentations.getPresentation(target.action());
            JsonObject node;
            if (target.action() instanceof Separator) {
                node = MenuWire.node(target.id(), "separator", null, null);
            } else if (target.group()) {
                if (presentation.getText() == null) continue;
                node = MenuWire.submenu(target.id(), presentation.getText(), null, true);
                MenuWire.addState(node, state(target.action(), presentation));
            } else {
                if (presentation.getText() == null) continue;
                String title = "CloseEditor".equals(target.actionId()) ? "Close Editor" : presentation.getText();
                Shortcut shortcut = shortcut(target.actionId());
                var state = state(target.action(), presentation);
                if (MAC_KEYS.containsKey(id(target))) {
                    standaloneIds.put(target.actionId(), target.id());
                    if ("CloseEditor".equals(target.actionId()) && !entries.contains(target.action())) {
                        state = new MenuWire.State(false, true, null);
                    }
                }
                node = MenuWire.item(target.id(), title, null, shortcut.mods(), shortcut.key(), state);
            }
            nodes.add(node);
        }
        return nodes;
    }

    private static void appendIfMissing(List<AnAction> actions, ActionManager manager, String id) {
        AnAction action = manager.getAction(id);
        if (action != null && !actions.contains(action)) actions.add(action);
    }

    private Map<Key, Target> reconcile(int parent, List<? extends AnAction> actions, PresentationFactory presentations) {
        var previous = children.getOrDefault(parent, Map.of());
        var updated = new LinkedHashMap<Key, Target>();
        var counts = new HashMap<Object, Integer>();
        var manager = ActionManager.getInstance();
        for (AnAction action : actions) {
            String id = manager.getId(action);
            Object identity = id != null ? id : action;
            var key = new Key(identity, counts.merge(identity, 1, Integer::sum));
            Target prior = previous.get(key);
            boolean group = action instanceof ActionGroup && !Utils.isSubmenuSuppressed(presentations.getPresentation(action));
            if (prior != null && prior.group() != group) {
                remove(prior.id());
                prior = null;
            }
            var target = new Target(prior == null ? nextId++ : prior.id(), action, id, group);
            updated.put(key, target);
            targets.put(target.id(), target);
        }
        previous.forEach((key, target) -> {
            if (!updated.containsKey(key)) remove(target.id());
        });
        children.put(parent, updated);
        return updated;
    }

    private void remove(int id) {
        targets.remove(id);
        var descendants = children.remove(id);
        if (descendants != null) descendants.values().forEach(target -> remove(target.id()));
    }

    private static String id(Target target) {
        return target.actionId() == null ? "" : target.actionId();
    }

    private static MenuWire.State state(AnAction action, Presentation presentation) {
        Boolean checked = action instanceof Toggleable ? Toggleable.isSelected(presentation) : null;
        return new MenuWire.State(presentation.isEnabled(), presentation.isVisible(), checked);
    }

    private static Shortcut shortcut(String id) {
        if (id == null) return new Shortcut(List.of(), null);
        String standard = MAC_KEYS.get(id);
        if (standard != null) {
            return new Shortcut(SEARCH_IN_FILES.contains(id) ? List.of("cmd", "shift") : List.of("cmd"), standard);
        }
        var mac = KeymapManager.getInstance().getKeymap("Mac OS X 10.5+");
        if (mac == null) return new Shortcut(List.of(), null);
        for (var binding : mac.getShortcuts(id)) {
            if (!(binding instanceof KeyboardShortcut keyboard) || keyboard.getSecondKeyStroke() != null) continue;
            KeyStroke key = keyboard.getFirstKeyStroke();
            int modifiers = key.getModifiers();
            // Avoid claiming stock macOS shortcuts owned by the viewer itself.
            if ((modifiers & InputEvent.META_DOWN_MASK) == 0) continue;
            int code = key.getKeyCode();
            if (code < KeyEvent.VK_A || code > KeyEvent.VK_Z) continue;
            String letter = String.valueOf((char) ('a' + code - KeyEvent.VK_A));
            var mods = new ArrayList<>(List.of("cmd"));
            if ((modifiers & InputEvent.SHIFT_DOWN_MASK) != 0) mods.add("shift");
            if ((modifiers & InputEvent.ALT_DOWN_MASK) != 0) mods.add("alt");
            if ((modifiers & InputEvent.CTRL_DOWN_MASK) != 0) mods.add("ctrl");
            if ((mods.size() == 1 && "qhmows".contains(letter))
                    || (mods.equals(List.of("cmd", "alt")) && "h".equals(letter))) continue;
            return new Shortcut(mods, letter);
        }
        return new Shortcut(List.of(), null);
    }
}
