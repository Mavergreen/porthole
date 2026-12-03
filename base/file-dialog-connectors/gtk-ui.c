/* Native standard dialogs for GTK2/3/4. Load before the Gtk file chooser connector. */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <gio/gio.h>
#include <gmodule.h>
#include <link.h>
#include <json-glib/json-glib.h>

#define HELPER "/usr/local/bin/porthole-file-dialog"
#define MAX_BYTES 262144
#define MAX_ACTIONS 16
#define RESPONSE_NONE (-1)
#define RESPONSE_CANCEL (-6)
#define RESPONSE_CLOSE (-7)
#define RESPONSE_DELETE (-4)

typedef struct {
    gint id;
    gchar *label;
    gboolean selected;
    gboolean default_action;
    gboolean cancel;
    gboolean enabled;
} Action;

typedef struct {
    Action actions[MAX_ACTIONS];
    guint count;
} Actions;

typedef enum { UNAVAILABLE, CANCELLED, ACCEPTED } Outcome;

typedef struct { const gchar *name; gpointer result; } Symbol;

static int inspect_gtk(struct dl_phdr_info *info, size_t size, void *data) {
    (void)size;
    Symbol *symbol = data;
    const gchar *basename = strrchr(info->dlpi_name, '/');
    basename = basename ? basename + 1 : info->dlpi_name;
    if (!g_str_has_prefix(basename, "libgtk-") && !g_str_has_prefix(basename, "libgdk-"))
        return 0;
    gpointer handle = dlopen(info->dlpi_name, RTLD_LAZY | RTLD_NOLOAD);
    if (!handle)
        return 0;
    symbol->result = dlsym(handle, symbol->name);
    dlclose(handle);
    return symbol->result != NULL;
}

static gpointer gtk_symbol(const gchar *name) {
    Symbol symbol = {name, dlsym(RTLD_NEXT, name)};
    if (!symbol.result)
        dl_iterate_phdr(inspect_gtk, &symbol);
    return symbol.result;
}

static void clear_actions(Actions *actions) {
    for (guint i = 0; i < actions->count; i++)
        g_free(actions->actions[i].label);
}

static const gchar *member_string(JsonObject *object, const gchar *key) {
    JsonNode *node = json_object_get_member(object, key);
    return node && JSON_NODE_HOLDS_VALUE(node) && json_node_get_value_type(node) == G_TYPE_STRING
        ? json_node_get_string(node) : NULL;
}

static Outcome helper_result(GSubprocess *process, GAsyncResult *result, const Actions *actions, gint *id, JsonObject **values) {
    g_autofree gchar *output = NULL;
    g_autoptr(JsonParser) parser = json_parser_new();
    if (!g_subprocess_communicate_utf8_finish(process, result, &output, NULL, NULL) ||
        !g_subprocess_get_successful(process) || !output || strlen(output) > MAX_BYTES ||
        !json_parser_load_from_data(parser, output, -1, NULL))
        return CANCELLED;
    JsonNode *root = json_parser_get_root(parser);
    if (!root || !JSON_NODE_HOLDS_OBJECT(root))
        return CANCELLED;
    JsonObject *reply = json_node_get_object(root);
    const gchar *status = member_string(reply, "outcome");
    if (g_strcmp0(status, "unavailable") == 0)
        return UNAVAILABLE;
    if (g_strcmp0(status, "accepted") != 0)
        return CANCELLED;
    const gchar *selected = member_string(reply, "action_id");
    for (guint i = 0; i < actions->count; i++) {
        const Action *action = &actions->actions[i];
        gchar encoded[32];
        g_snprintf(encoded, sizeof encoded, "%d", action->id);
        if (action->enabled && g_strcmp0(encoded, selected) == 0) {
            *id = action->id;
            JsonNode *node = json_object_get_member(reply, "values");
            if (values && node && JSON_NODE_HOLDS_OBJECT(node))
                *values = json_object_ref(json_node_get_object(node));
            return ACCEPTED;
        }
    }
    return CANCELLED;
}

static guint gtk_major(void) {
    guint (*major)(void) = gtk_symbol("gtk_get_major_version");
    const guint *legacy = gtk_symbol("gtk_major_version");
    return major ? major() : legacy ? *legacy : 0;
}

static gpointer gtk_parent_window(gpointer widget, guint major) {
    if (major == 4) {
        gpointer (*get_root)(gpointer) = gtk_symbol("gtk_widget_get_root");
        return get_root ? get_root(widget) : NULL;
    }
    gpointer (*toplevel)(gpointer) = gtk_symbol("gtk_widget_get_toplevel");
    return toplevel ? toplevel(widget) : NULL;
}

static gulong window_xid(gpointer window, guint major) {
    if (!window || !g_type_check_instance_is_a(window, g_type_from_name("GtkWindow")))
        return 0;
    const gchar *getter = major == 4 ? "gtk_native_get_surface" : "gtk_widget_get_window";
    const gchar *get_xid = major == 4 ? "gdk_x11_surface_get_xid" :
        major == 3 ? "gdk_x11_window_get_xid" : "gdk_x11_drawable_get_xid";
    gpointer (*surface)(gpointer) = gtk_symbol(getter);
    gulong (*xid)(gpointer) = gtk_symbol(get_xid);
    if (!surface || !xid)
        return 0;
    gpointer drawable = surface(window);
    if (!drawable)
        return 0;
    if (major >= 3) {
        GType (*get_type)(void) = gtk_symbol(major == 4
            ? "gdk_x11_surface_get_type" : "gdk_x11_window_get_type");
        if (!get_type || !g_type_check_instance_is_a(drawable, get_type()))
            return 0;
    }
    return xid(drawable);
}

static void add_string(JsonBuilder *builder, const gchar *key, const gchar *value) {
    json_builder_set_member_name(builder, key);
    json_builder_add_string_value(builder, value);
}

static void add_flag(JsonBuilder *builder, const gchar *key, gboolean value) {
    json_builder_set_member_name(builder, key);
    json_builder_add_boolean_value(builder, value);
}

static gchar *encode_request(const gchar *kind, gpointer parent, guint major, const gchar *title,
                             const gchar *message, const Actions *actions, JsonNode *fields, JsonNode *postscript_names) {
    gulong xid = window_xid(parent, major);
    if ((parent && !xid) || !actions->count || !title || !g_utf8_validate(title, -1, NULL) ||
        (message && !g_utf8_validate(message, -1, NULL)))
        return NULL;
    g_autoptr(JsonBuilder) builder = json_builder_new();
    json_builder_begin_object(builder);
    add_string(builder, "kind", kind);
    add_string(builder, "scope", xid ? "window" : "application");
    if (xid) {
        gchar owner[40];
        g_snprintf(owner, sizeof owner, "x11:%lx", xid);
        add_string(builder, "owner", owner);
    }
    add_string(builder, "title", title);
    if (message && *message)
        add_string(builder, "message", message);
    json_builder_set_member_name(builder, "fields");
    if (fields)
        json_builder_add_value(builder, json_node_copy(fields));
    else {
        json_builder_begin_array(builder);
        json_builder_end_array(builder);
    }
    if (postscript_names) {
        json_builder_set_member_name(builder, "postscript_names");
        json_builder_add_value(builder, json_node_copy(postscript_names));
    }
    json_builder_set_member_name(builder, "actions");
    json_builder_begin_array(builder);
    for (guint i = 0; i < actions->count; i++) {
        const Action *action = &actions->actions[i];
        gchar id[32];
        if (!action->label || !*action->label || !g_utf8_validate(action->label, -1, NULL))
            return NULL;
        g_snprintf(id, sizeof id, "%d", action->id);
        json_builder_begin_object(builder);
        add_string(builder, "id", id);
        add_string(builder, "label", action->label);
        if (action->default_action && action->enabled)
            add_flag(builder, "default", TRUE);
        if (action->cancel && action->enabled)
            add_flag(builder, "cancel", TRUE);
        if (!action->enabled)
            add_flag(builder, "enabled", FALSE);
        if (g_str_equal(kind, "popup"))
            add_flag(builder, "checked", action->selected);
        json_builder_end_object(builder);
    }
    json_builder_end_array(builder);
    json_builder_end_object(builder);
    g_autoptr(JsonNode) root = json_builder_get_root(builder);
    g_autoptr(JsonGenerator) generator = json_generator_new();
    json_generator_set_root(generator, root);
    gsize size;
    gchar *encoded = json_generator_to_data(generator, &size);
    if (size > MAX_BYTES) {
        g_free(encoded);
        return NULL;
    }
    return encoded;
}

static GSubprocess *start_helper(void) {
    return g_subprocess_new(G_SUBPROCESS_FLAGS_STDIN_PIPE | G_SUBPROCESS_FLAGS_STDOUT_PIPE |
                            G_SUBPROCESS_FLAGS_STDERR_SILENCE, NULL, HELPER, "--native-ui", NULL);
}

/* Turn GTK mnemonics into display text. Double underscores are literal. */
static gchar *button_label(const gchar *label, gboolean mnemonic) {
    if (!label || !mnemonic)
        return g_strdup(label);
    GString *result = g_string_new(NULL);
    while (*label) {
        if (*label == '_' && label[1])
            label++;
        g_string_append_c(result, *label++);
    }
    return g_string_free(result, FALSE);
}

typedef struct {
    GSubprocess *process;
    Actions actions;
    GMainLoop *loop;
    Outcome outcome;
    gint id;
    gboolean interrupted;
} DialogRun;

static void dialog_output(GObject *process, GAsyncResult *result, gpointer data) {
    DialogRun *run = data;
    if (!run->interrupted)
        run->outcome = helper_result(G_SUBPROCESS(process), result, &run->actions, &run->id, NULL);
    else
        g_subprocess_communicate_utf8_finish(G_SUBPROCESS(process), result, NULL, NULL, NULL);
    g_main_loop_quit(run->loop);
}

static void dialog_response(gpointer widget, gint id, gpointer data) {
    (void)widget;
    DialogRun *run = data;
    if (!run->interrupted) {
        run->id = id;
        run->interrupted = TRUE;
        g_subprocess_force_exit(run->process);
    }
}

static void dialog_destroy(gpointer widget, gpointer data) {
    dialog_response(widget, RESPONSE_NONE, data);
}

static gboolean valid_content(gpointer widget, gpointer message_area, gpointer action_area,
                              gpointer icon, guint *message_labels, gboolean in_message) {
    if (widget == action_area || widget == icon)
        return TRUE;
    in_message |= widget == message_area;
    GType type = G_OBJECT_TYPE(widget);
    if (in_message && type == g_type_from_name("GtkLabel"))
        return ++*message_labels <= 2;
    if (type != g_type_from_name("GtkBox") && type != g_type_from_name("GtkHBox") &&
        type != g_type_from_name("GtkVBox") && type != g_type_from_name("GtkAlignment"))
        return FALSE;
    GList *(*children)(gpointer) = gtk_symbol("gtk_container_get_children");
    gboolean valid = children != NULL;
    GList *list = children ? children(widget) : NULL;
    for (GList *child = list; child && valid; child = child->next)
        valid = valid_content(child->data, message_area, action_area, icon, message_labels, in_message);
    g_list_free(list);
    return valid;
}

static gboolean message_actions(gpointer dialog, gpointer area, Actions *actions) {
    GList *(*children)(gpointer) = gtk_symbol("gtk_container_get_children");
    gint (*response)(gpointer, gpointer) = gtk_symbol("gtk_dialog_get_response_for_widget");
    gpointer (*get_default)(gpointer) = gtk_symbol("gtk_window_get_default_widget");
    if (!children || !response || !get_default)
        return FALSE;
    gpointer default_widget = get_default(dialog);
    GList *list = children(area);
    gboolean valid = TRUE;
    for (GList *child = list; child && valid; child = child->next) {
        gpointer widget = child->data;
        if (G_OBJECT_TYPE(widget) != g_type_from_name("GtkButton")) {
            valid = FALSE;
            break;
        }
        gboolean visible, sensitive, mnemonic, stock;
        g_autofree gchar *label = NULL;
        g_object_get(widget, "visible", &visible, "sensitive", &sensitive, "use-underline", &mnemonic,
                     "use-stock", &stock, "label", &label, NULL);
        if (!visible)
            continue;
        gint id = response(dialog, widget);
        if (id == RESPONSE_NONE || actions->count == MAX_ACTIONS) {
            valid = FALSE;
            break;
        }
        for (guint i = 0; i < actions->count; i++)
            valid &= actions->actions[i].id != id;
        if (!valid)
            break;
        if (stock) {
            /* GTK2's standard OK, Cancel, etc. use GTK stock items. */
            struct {
                gchar *id, *label;
                guint modifier, keyval;
                gchar *domain;
            } item = {0};
            gboolean (*lookup)(const gchar *, gpointer) = gtk_symbol("gtk_stock_lookup");
            if (lookup && label && lookup(label, &item) && item.label) {
                g_free(label);
                label = g_strdup(g_dgettext(item.domain, item.label));
            }
            mnemonic = TRUE;
        }
        actions->actions[actions->count++] = (Action){
            .id = id, .label = button_label(label, mnemonic), .default_action = widget == default_widget,
            .enabled = sensitive,
        };
    }
    g_list_free(list);
    Action *cancel = NULL;
    for (guint i = 0; i < actions->count; i++) {
        Action *action = &actions->actions[i];
        if (!action->enabled)
            continue;
        if (action->id == RESPONSE_CANCEL || (action->id == RESPONSE_CLOSE && !cancel))
            cancel = action;
    }
    if (cancel)
        cancel->cancel = TRUE;
    return valid && actions->count;
}

int gtk_dialog_run(gpointer dialog) {
    int (*original)(gpointer) = gtk_symbol("gtk_dialog_run");
    guint major = gtk_major();
    if (!dialog || (major != 2 && major != 3) ||
        G_OBJECT_TYPE(dialog) != g_type_from_name("GtkMessageDialog"))
        return original ? original(dialog) : RESPONSE_NONE;
    if (g_object_get_data(dialog, "porthole-native-ui-dialog"))
        return RESPONSE_NONE;
    gpointer (*action_area)(gpointer) = gtk_symbol("gtk_dialog_get_action_area");
    gpointer (*message_area)(gpointer) = gtk_symbol("gtk_message_dialog_get_message_area");
    gpointer (*content_area)(gpointer) = gtk_symbol("gtk_dialog_get_content_area");
    gpointer (*image)(gpointer) = gtk_symbol("gtk_message_dialog_get_image");
    gpointer icon = image ? image(dialog) : NULL;
    guint message_labels = 0;
    if (!action_area || !message_area || !content_area ||
        (icon && G_OBJECT_TYPE(icon) != g_type_from_name("GtkImage")) ||
        !valid_content(content_area(dialog), message_area(dialog), action_area(dialog), icon, &message_labels, FALSE) ||
        message_labels != 2)
        return original ? original(dialog) : RESPONSE_NONE;

    g_autofree gchar *title = NULL, *primary = NULL, *secondary = NULL;
    g_autoptr(GObject) parent = NULL;
    gboolean markup, secondary_markup, visible;
    g_object_get(dialog, "title", &title, "text", &primary, "secondary-text", &secondary,
                 "use-markup", &markup, "secondary-use-markup", &secondary_markup, "visible", &visible,
                 "transient-for", &parent, NULL);
    if (markup || secondary_markup || visible)
        return original ? original(dialog) : RESPONSE_NONE;
    g_autofree gchar *message = NULL;
    if (title && *title)
        message = primary && secondary ? g_strjoin("\n\n", primary, secondary, NULL) : g_strdup(primary ? primary : secondary);
    else {
        g_free(title);
        title = g_strdup(primary ? primary : "");
        message = g_strdup(secondary);
    }

    DialogRun run = { .id = RESPONSE_NONE };
    g_autofree gchar *request = message_actions(dialog, action_area(dialog), &run.actions)
        ? encode_request("alert", parent, major, title, message, &run.actions, NULL, NULL) : NULL;
    run.process = request ? start_helper() : NULL;
    if (!run.process) {
        clear_actions(&run.actions);
        return original ? original(dialog) : RESPONSE_NONE;
    }
    g_autoptr(GObject) lifetime = g_object_ref(dialog);
    g_object_set_data(lifetime, "porthole-native-ui-dialog", &run);
    gulong response_handler = g_signal_connect(dialog, "response", G_CALLBACK(dialog_response), &run);
    gulong destroy_handler = g_signal_connect(dialog, "destroy", G_CALLBACK(dialog_destroy), &run);
    gulong owner_handler = parent ? g_signal_connect(parent, "destroy", G_CALLBACK(dialog_destroy), &run) : 0;
    run.loop = g_main_loop_new(g_main_context_get_thread_default(), FALSE);
    g_subprocess_communicate_utf8_async(run.process, request, NULL, dialog_output, &run);
    void (*leave)(void) = gtk_symbol("gdk_threads_leave");
    void (*enter)(void) = gtk_symbol("gdk_threads_enter");
    if (leave && enter)
        leave();
    g_main_loop_run(run.loop);
    if (leave && enter)
        enter();
    g_main_loop_unref(run.loop);
    g_object_unref(run.process);
    if (g_signal_handler_is_connected(dialog, response_handler))
        g_signal_handler_disconnect(dialog, response_handler);
    if (g_signal_handler_is_connected(dialog, destroy_handler))
        g_signal_handler_disconnect(dialog, destroy_handler);
    if (owner_handler && g_signal_handler_is_connected(parent, owner_handler))
        g_signal_handler_disconnect(parent, owner_handler);
    g_object_set_data(lifetime, "porthole-native-ui-dialog", NULL);
    if (!run.interrupted && run.outcome == CANCELLED) {
        run.id = RESPONSE_DELETE;
        for (guint i = 0; i < run.actions.count; i++)
            if (run.actions.actions[i].cancel && run.actions.actions[i].enabled) {
                run.id = run.actions.actions[i].id;
                break;
            }
    }
    clear_actions(&run.actions);
    if (run.interrupted)
        return run.id;
    if (run.outcome == UNAVAILABLE)
        return original ? original(dialog) : RESPONSE_NONE;
    g_signal_emit_by_name(dialog, "response", run.id);
    return run.id;
}

typedef void (*Choose)(gpointer, gpointer, GCancellable *, GAsyncReadyCallback, gpointer);

typedef struct {
    Actions actions;
    GSubprocess *process;
    GObject *parent;
    Choose original;
    gulong cancel_handler;
    gulong owner_handler;
    gint cancel_button;
    gboolean owner_closed;
} Alert;

static const gchar native_alert_tag;

static void free_alert(gpointer data) {
    Alert *alert = data;
    clear_actions(&alert->actions);
    g_clear_object(&alert->process);
    g_clear_object(&alert->parent);
    g_free(alert);
}

static void stop_alert(GCancellable *cancellable, gpointer process) {
    (void)cancellable;
    g_subprocess_force_exit(G_SUBPROCESS(process));
}

static void close_alert(gpointer widget, gpointer data) {
    (void)widget;
    Alert *alert = data;
    alert->owner_closed = TRUE;
    g_subprocess_force_exit(alert->process);
}

static void finish_stock_alert(GObject *source, GAsyncResult *result, gpointer data) {
    g_autoptr(GTask) task = data;
    gint (*original_finish)(gpointer, GAsyncResult *, GError **) =
        gtk_symbol("gtk_alert_dialog_choose_finish");
    GError *error = NULL;
    gint id = original_finish(source, result, &error);
    if (error)
        g_task_return_error(task, error);
    else
        g_task_return_int(task, id);
}

static void finish_alert(GObject *process, GAsyncResult *result, gpointer data) {
    g_autoptr(GTask) task = data;
    Alert *alert = g_task_get_task_data(task);
    GCancellable *cancellable = g_task_get_cancellable(task);
    if (alert->cancel_handler)
        g_cancellable_disconnect(cancellable, alert->cancel_handler);
    if (alert->owner_handler && g_signal_handler_is_connected(alert->parent, alert->owner_handler))
        g_signal_handler_disconnect(alert->parent, alert->owner_handler);
    gint id = -1;
    Outcome outcome = helper_result(G_SUBPROCESS(process), result, &alert->actions, &id, NULL);
    GQuark (*error_quark)(void) = gtk_symbol("gtk_dialog_error_quark");
    if (cancellable && g_cancellable_is_cancelled(cancellable)) {
        /* GTK_DIALOG_ERROR_CANCELLED */
        g_task_return_new_error(task, error_quark(), 1, "%s", "The dialog was cancelled");
    } else if (alert->owner_closed || (outcome == CANCELLED && alert->cancel_button < 0)) {
        /* GTK_DIALOG_ERROR_DISMISSED */
        g_task_return_new_error(task, error_quark(), 2, "%s", "The dialog was dismissed");
    } else if (outcome == UNAVAILABLE) {
gpointer source = g_task_get_source_object(task);
alert->original(source, alert->parent, cancellable,
                        finish_stock_alert, g_steal_pointer(&task));
    } else {
        g_task_return_int(task, outcome == ACCEPTED ? id : alert->cancel_button);
    }
}

void gtk_alert_dialog_choose(gpointer alert, gpointer parent, GCancellable *cancellable,
                             GAsyncReadyCallback callback, gpointer callback_data) {
    Choose original = gtk_symbol("gtk_alert_dialog_choose");
    if (!original)
        return;
    if (!alert || G_OBJECT_TYPE(alert) != g_type_from_name("GtkAlertDialog") ||
        !gtk_symbol("gtk_dialog_error_quark") ||
        !gtk_symbol("gtk_alert_dialog_choose_finish") || gtk_major() != 4) {
        original(alert, parent, cancellable, callback, callback_data);
        return;
    }
    g_autofree gchar *title = NULL, *detail = NULL;
    g_auto(GStrv) labels = NULL;
    gint default_button, cancel_button;
    gboolean modal;
    g_object_get(alert, "message", &title, "detail", &detail, "buttons", &labels,
                 "default-button", &default_button, "cancel-button", &cancel_button, "modal", &modal, NULL);
    guint count = labels ? g_strv_length(labels) : 0;
    if (!modal || count > MAX_ACTIONS) {
        original(alert, parent, cancellable, callback, callback_data);
        return;
    }
    Alert *state = g_new0(Alert, 1);
    state->cancel_button = cancel_button >= 0 && (guint)cancel_button < count ? cancel_button : -1;
    if (!count) {
        state->cancel_button = 0;
        state->actions.actions[state->actions.count++] = (Action){
            .id = 0, .label = button_label(g_dgettext("gtk40", "_Close"), TRUE),
            .default_action = TRUE, .enabled = TRUE,
        };
    }
    for (guint i = 0; i < count; i++) {
        state->actions.actions[state->actions.count++] = (Action){
            .id = (gint)i, .label = button_label(labels[i], TRUE), .default_action = (gint)i == default_button,
            .cancel = (gint)i == state->cancel_button, .enabled = TRUE,
        };
    }
    g_autofree gchar *request = encode_request("alert", parent, 4, title, detail, &state->actions, NULL, NULL);
    state->process = request ? start_helper() : NULL;
    if (!state->process) {
        free_alert(state);
        original(alert, parent, cancellable, callback, callback_data);
        return;
    }
    state->original = original;
    if (parent) {
        state->parent = g_object_ref(parent);
        state->owner_handler = g_signal_connect(parent, "unrealize", G_CALLBACK(close_alert), state);
    }
    if (cancellable)
        state->cancel_handler = g_cancellable_connect(cancellable, G_CALLBACK(stop_alert), state->process, NULL);
    GTask *task = g_task_new(alert, cancellable, callback, callback_data);
    g_task_set_check_cancellable(task, FALSE);
    g_task_set_source_tag(task, (gpointer)&native_alert_tag);
    g_task_set_task_data(task, state, free_alert);
    g_subprocess_communicate_utf8_async(state->process, request, NULL, finish_alert, task);
}

void gtk_alert_dialog_show(gpointer alert, gpointer parent) {
    gtk_alert_dialog_choose(alert, parent, NULL, NULL, NULL);
}

gint gtk_alert_dialog_choose_finish(gpointer alert, GAsyncResult *result, GError **error) {
    if (G_IS_TASK(result) && g_task_is_valid(result, alert) &&
        g_task_get_source_tag(G_TASK(result)) == &native_alert_tag)
        return g_task_propagate_int(G_TASK(result), error);
    gint (*original)(gpointer, GAsyncResult *, GError **) = gtk_symbol("gtk_alert_dialog_choose_finish");
    return original ? original(alert, result, error) : -1;
}

typedef struct {
    Actions actions;
    GSubprocess *process;
    GObject *combo;
    GObject *owner;
    gulong destroy_handler;
    gulong owner_handler;
    gboolean interrupted;
} Combo;

static void stop_combo(Combo *combo) {
    combo->interrupted = TRUE;
    g_subprocess_force_exit(combo->process);
}

static void destroy_combo(gpointer widget, gpointer data) {
    (void)widget;
    stop_combo(data);
}

static gboolean combo_actions(gpointer combo, Actions *actions) {
    /* GtkTreeIter's public fields are the same on GTK2 and GTK3. */
    struct { gint stamp; gpointer user_data, user_data2, user_data3; } iterator;
    gpointer (*get_model)(gpointer) = gtk_symbol("gtk_combo_box_get_model");
    gint (*active)(gpointer) = gtk_symbol("gtk_combo_box_get_active");
    gboolean (*first)(gpointer, gpointer) = gtk_symbol("gtk_tree_model_get_iter_first");
    gboolean (*next)(gpointer, gpointer) = gtk_symbol("gtk_tree_model_iter_next");
    void (*get_value)(gpointer, gpointer, gint, GValue *) = gtk_symbol("gtk_tree_model_get_value");
    gpointer (*separator)(gpointer) = gtk_symbol("gtk_combo_box_get_row_separator_func");
    if (!get_model || !active || !first || !next || !get_value || !separator || separator(combo))
        return FALSE;
    gboolean editable;
    gint column;
    g_object_get(combo, "has-entry", &editable, "entry-text-column", &column, NULL);
    gpointer model = get_model(combo);
    if (editable || column < 0 || !model || G_OBJECT_TYPE(model) != g_type_from_name("GtkListStore") ||
        !first(model, &iterator))
        return FALSE;
    gint current = active(combo);
    do {
        if (actions->count == MAX_ACTIONS)
            return FALSE;
        GValue value = G_VALUE_INIT;
        get_value(model, &iterator, column, &value);
        gchar *label = G_VALUE_HOLDS_STRING(&value) ? g_value_dup_string(&value) : NULL;
        g_value_unset(&value);
        if (!label)
            return FALSE;
        gint id = (gint)actions->count;
        actions->actions[actions->count++] = (Action){
            .id = id, .label = label, .selected = id == current, .enabled = TRUE,
        };
    } while (next(model, &iterator));
    return TRUE;
}

static gboolean same_combo_items(const Actions *before, const Actions *after) {
    if (before->count != after->count)
        return FALSE;
    for (guint i = 0; i < before->count; i++)
        if (!g_str_equal(before->actions[i].label, after->actions[i].label))
            return FALSE;
    return TRUE;
}

static void combo_output(GObject *process, GAsyncResult *result, gpointer data) {
    Combo *combo = data;
    gint id = -1;
    Outcome outcome = helper_result(G_SUBPROCESS(process), result, &combo->actions, &id, NULL);
    if (combo->destroy_handler && g_signal_handler_is_connected(combo->combo, combo->destroy_handler))
        g_signal_handler_disconnect(combo->combo, combo->destroy_handler);
    if (combo->owner_handler && g_signal_handler_is_connected(combo->owner, combo->owner_handler))
        g_signal_handler_disconnect(combo->owner, combo->owner_handler);
    g_object_set_data(combo->combo, "porthole-native-ui-combo", NULL);
    if (!combo->interrupted && outcome == UNAVAILABLE) {
        void (*original)(gpointer) = gtk_symbol("gtk_combo_box_popup");
        if (original)
            original(combo->combo);
    } else if (!combo->interrupted && outcome == ACCEPTED) {
        Actions now = {0};
        void (*set_active)(gpointer, gint) = gtk_symbol("gtk_combo_box_set_active");
        if (set_active && combo_actions(combo->combo, &now) && same_combo_items(&combo->actions, &now))
            set_active(combo->combo, id);
        clear_actions(&now);
    }
    clear_actions(&combo->actions);
    g_object_unref(combo->process);
    g_object_unref(combo->combo);
    g_object_unref(combo->owner);
    g_free(combo);
}

void gtk_combo_box_popup(gpointer widget) {
    void (*original)(gpointer) = gtk_symbol("gtk_combo_box_popup");
    guint major = gtk_major();
    if (!original || !widget)
        return;
    if (g_object_get_data(widget, "porthole-native-ui-combo"))
        return;
    if (major != 3 || G_OBJECT_TYPE(widget) != g_type_from_name("GtkComboBoxText")) {
        original(widget);
        return;
    }
    gpointer owner = gtk_parent_window(widget, major);
    Combo *combo = g_new0(Combo, 1);
    g_autofree gchar *request = owner && combo_actions(widget, &combo->actions)
        ? encode_request("popup", owner, major, "", NULL, &combo->actions, NULL, NULL) : NULL;
    combo->process = request ? start_helper() : NULL;
    if (!combo->process) {
        clear_actions(&combo->actions);
        g_free(combo);
        original(widget);
        return;
    }
    combo->combo = g_object_ref(widget);
    combo->owner = g_object_ref(owner);
    g_object_set_data(widget, "porthole-native-ui-combo", combo);
    combo->destroy_handler = g_signal_connect(widget, "destroy", G_CALLBACK(destroy_combo), combo);
    combo->owner_handler = g_signal_connect(owner, "destroy", G_CALLBACK(destroy_combo), combo);
    g_subprocess_communicate_utf8_async(combo->process, request, NULL, combo_output, combo);
}

void gtk_combo_box_popdown(gpointer widget) {
    void (*original)(gpointer) = gtk_symbol("gtk_combo_box_popdown");
    Combo *combo = widget ? g_object_get_data(widget, "porthole-native-ui-combo") : NULL;
    if (combo)
        stop_combo(combo);
    else if (original)
        original(widget);
}

typedef struct {
    gchar *name;
    GVariant *target;
} MenuItem;

typedef struct {
    Actions actions;
    MenuItem items[MAX_ACTIONS];
    GSubprocess *process;
    GObject *button;
    GObject *owner;
    GMenuModel *model;
    gulong owner_handler;
    gulong button_handler;
    gulong model_revision;
    gboolean interrupted;
} Menu;

static void clear_menu(Menu *menu) {
    for (guint i = 0; i < menu->actions.count; i++) {
        g_free(menu->items[i].name);
        g_clear_pointer(&menu->items[i].target, g_variant_unref);
    }
    clear_actions(&menu->actions);
    g_clear_object(&menu->process);
    g_clear_object(&menu->button);
    g_clear_object(&menu->owner);
    g_clear_object(&menu->model);
    g_free(menu);
}

static gboolean query_menu_action(gpointer window, const gchar *name, GVariant *target,
                                  gboolean *enabled, gboolean *checked) {
    gpointer group = NULL;
    if (g_str_has_prefix(name, "win."))
        group = window;
    if (g_str_has_prefix(name, "app.")) {
        gpointer (*application)(gpointer) = gtk_symbol("gtk_window_get_application");
        group = application ? application(window) : NULL;
    }
    if (!G_IS_ACTION_GROUP(group))
        return FALSE;
    const GVariantType *parameter_type;
    g_autoptr(GVariant) state = NULL;
    if (!g_action_group_query_action(group, name + 4, enabled, &parameter_type, NULL, NULL, &state) ||
        (target && (!parameter_type || !g_variant_is_of_type(target, parameter_type))) ||
        (!target && parameter_type))
        return FALSE;
    *checked = state && (target ? g_variant_equal(state, target) :
        g_variant_is_of_type(state, G_VARIANT_TYPE_BOOLEAN) && g_variant_get_boolean(state));
    return TRUE;
}

static gboolean menu_actions(Menu *menu) {
    gint count = g_menu_model_get_n_items(menu->model);
    if (count < 1 || count > MAX_ACTIONS)
        return FALSE;
    for (gint i = 0; i < count; i++) {
        g_autoptr(GMenuLinkIter) links = g_menu_model_iterate_item_links(menu->model, i);
        if (g_menu_link_iter_next(links))
            return FALSE;
        g_autoptr(GMenuAttributeIter) attributes = g_menu_model_iterate_item_attributes(menu->model, i);
        const gchar *attribute;
        GVariant *value;
        while (g_menu_attribute_iter_get_next(attributes, &attribute, &value)) {
            g_variant_unref(value);
            if (!g_str_equal(attribute, G_MENU_ATTRIBUTE_ACTION) &&
                !g_str_equal(attribute, G_MENU_ATTRIBUTE_TARGET) &&
                !g_str_equal(attribute, G_MENU_ATTRIBUTE_LABEL))
                return FALSE;
        }
        g_autofree gchar *label = NULL, *name = NULL;
        if (!g_menu_model_get_item_attribute(menu->model, i, G_MENU_ATTRIBUTE_LABEL, "s", &label) ||
            !g_menu_model_get_item_attribute(menu->model, i, G_MENU_ATTRIBUTE_ACTION, "s", &name))
            return FALSE;
        g_autoptr(GVariant) target = g_menu_model_get_item_attribute_value(menu->model, i, G_MENU_ATTRIBUTE_TARGET, NULL);
        gboolean enabled, checked;
        if (!query_menu_action(menu->owner, name, target, &enabled, &checked))
            return FALSE;
        menu->items[i] = (MenuItem){g_steal_pointer(&name), g_steal_pointer(&target)};
        menu->actions.actions[menu->actions.count++] = (Action){
            .id = i, .label = button_label(label, TRUE), .selected = checked, .enabled = enabled,
        };
    }
    return TRUE;
}

static void close_menu(gpointer widget, gpointer data) {
    (void)widget;
    Menu *menu = data;
    menu->interrupted = TRUE;
    g_subprocess_force_exit(menu->process);
}

static void menu_model_changed(GMenuModel *model, gint position, gint removed, gint added, gpointer data) {
    (void)model;
    (void)position;
    (void)removed;
    (void)added;
    close_menu(NULL, data);
}

static void menu_output(GObject *process, GAsyncResult *result, gpointer data) {
    Menu *menu = data;
    gint id = -1;
    Outcome outcome = helper_result(G_SUBPROCESS(process), result, &menu->actions, &id, NULL);
    g_signal_handler_disconnect(menu->owner, menu->owner_handler);
    g_signal_handler_disconnect(menu->button, menu->button_handler);
    g_signal_handler_disconnect(menu->model, menu->model_revision);
    g_object_set_data(menu->button, "porthole-native-ui-menu", NULL);
    if (!menu->interrupted && outcome == UNAVAILABLE) {
        void (*original)(gpointer) = gtk_symbol("gtk_menu_button_popup");
        if (original)
            original(menu->button);
    } else if (!menu->interrupted && outcome == ACCEPTED) {
        GMenuModel *(*model)(gpointer) = gtk_symbol("gtk_menu_button_get_menu_model");
        gboolean (*activate)(gpointer, const gchar *, GVariant *) =
            gtk_symbol("gtk_widget_activate_action_variant");
        MenuItem *item = &menu->items[id];
        gboolean enabled, checked;
        if (model && model(menu->button) == menu->model && activate &&
            query_menu_action(menu->owner, item->name, item->target, &enabled, &checked) && enabled)
            activate(menu->button, item->name, item->target);
    }
    clear_menu(menu);
}

void gtk_menu_button_popup(gpointer button) {
    void (*original)(gpointer) = gtk_symbol("gtk_menu_button_popup");
    GMenuModel *(*model)(gpointer) = gtk_symbol("gtk_menu_button_get_menu_model");
    if (!original || !button)
        return;
    if (g_object_get_data(button, "porthole-native-ui-menu"))
        return;
    if (gtk_major() != 4 || G_OBJECT_TYPE(button) != g_type_from_name("GtkMenuButton") || !model) {
        original(button);
        return;
    }
    gpointer owner = gtk_parent_window(button, 4);
    GMenuModel *items = model(button);
    if (!window_xid(owner, 4) || !items) {
        original(button);
        return;
    }
    Menu *menu = g_new0(Menu, 1);
    menu->button = g_object_ref(button);
    menu->owner = g_object_ref(owner);
    menu->model = g_object_ref(items);
    g_autofree gchar *request = menu_actions(menu)
        ? encode_request("popup", owner, 4, "", NULL, &menu->actions, NULL, NULL) : NULL;
    menu->process = request ? start_helper() : NULL;
    if (!menu->process) {
        clear_menu(menu);
        original(button);
        return;
    }
    g_object_set_data(button, "porthole-native-ui-menu", menu);
    menu->owner_handler = g_signal_connect(owner, "unrealize", G_CALLBACK(close_menu), menu);
    menu->button_handler = g_signal_connect(button, "unrealize", G_CALLBACK(close_menu), menu);
    menu->model_revision = g_signal_connect(items, "items-changed", G_CALLBACK(menu_model_changed), menu);
    g_subprocess_communicate_utf8_async(menu->process, request, NULL, menu_output, menu);
}

void gtk_menu_button_popdown(gpointer button) {
    void (*original)(gpointer) = gtk_symbol("gtk_menu_button_popdown");
    Menu *menu = button ? g_object_get_data(button, "porthole-native-ui-menu") : NULL;
    if (menu)
        close_menu(button, menu);
    else if (original)
        original(button);
}

/* GTK4's public GdkRGBA stores normalized sRGB components as floats. */
typedef struct { float red, green, blue, alpha; } RGBA;
typedef void (*ChooseColor)(gpointer, gpointer, const RGBA *, GCancellable *,
                            GAsyncReadyCallback, gpointer);
typedef RGBA *(*ChooseColorFinish)(gpointer, GAsyncResult *, GError **);

typedef struct {
    Actions actions;
    GSubprocess *process;
    GObject *parent;
    RGBA initial;
    gboolean alpha;
    gulong cancel_handler;
    gulong owner_handler;
    gboolean owner_closed;
} Color;

static const gchar native_color_tag;

static void free_color(gpointer data) {
    Color *color = data;
    clear_actions(&color->actions);
    g_clear_object(&color->process);
    g_clear_object(&color->parent);
    g_free(color);
}

static void close_color(gpointer widget, gpointer data) {
    (void)widget;
    Color *color = data;
    color->owner_closed = TRUE;
    g_subprocess_force_exit(color->process);
}

static JsonNode *encode_color(const RGBA *initial, gboolean alpha) {
    const float components[] = {initial->red, initial->green, initial->blue, alpha ? initial->alpha : 1.f};
    g_autoptr(JsonBuilder) builder = json_builder_new();
    json_builder_begin_array(builder);
    json_builder_begin_object(builder);
    add_string(builder, "id", "color");
    add_string(builder, "label", g_dgettext("gtk40", "Color"));
    add_string(builder, "type", "color");
    add_flag(builder, "alpha", alpha);
    json_builder_set_member_name(builder, "initial");
    json_builder_begin_array(builder);
    for (guint i = 0; i < G_N_ELEMENTS(components); i++) {
        double value = components[i];
        if (!(value >= 0.0 && value <= 1.0))
            return NULL;
        json_builder_add_int_value(builder, (gint64)(value * 65535.0 + 0.5));
    }
    json_builder_end_array(builder);
    json_builder_end_object(builder);
    json_builder_end_array(builder);
    return json_builder_get_root(builder);
}

static gboolean decode_color(JsonObject *values, gboolean alpha, RGBA *color) {
    if (!values || json_object_get_size(values) != 1)
        return FALSE;
    JsonNode *node = json_object_get_member(values, "color");
    if (!node || !JSON_NODE_HOLDS_ARRAY(node))
        return FALSE;
    JsonArray *array = json_node_get_array(node);
    float components[4];
    if (json_array_get_length(array) != G_N_ELEMENTS(components))
        return FALSE;
    for (guint i = 0; i < G_N_ELEMENTS(components); i++) {
        JsonNode *channel = json_array_get_element(array, i);
        if (!JSON_NODE_HOLDS_VALUE(channel) || json_node_get_value_type(channel) != G_TYPE_INT64)
            return FALSE;
        gint64 component = json_node_get_int(channel);
        if (component < 0 || component > 65535 || (i == 3 && !alpha && component != 65535))
            return FALSE;
        components[i] = (float)component / 65535.f;
    }
    *color = (RGBA){components[0], components[1], components[2], components[3]};
    return TRUE;
}

static void finish_stock_color(GObject *source, GAsyncResult *result, gpointer data) {
    g_autoptr(GTask) task = data;
    ChooseColorFinish finish = gtk_symbol("gtk_color_dialog_choose_rgba_finish");
    GDestroyNotify release = gtk_symbol("gdk_rgba_free");
    GError *error = NULL;
    RGBA *response = finish(source, result, &error);
    if (error)
        g_task_return_error(task, error);
    else
        g_task_return_pointer(task, response, release);
}

static void finish_color(GObject *process, GAsyncResult *result, gpointer data) {
    g_autoptr(GTask) task = data;
    Color *color = g_task_get_task_data(task);
    GCancellable *cancellable = g_task_get_cancellable(task);
    if (color->cancel_handler)
        g_cancellable_disconnect(cancellable, color->cancel_handler);
    if (color->owner_handler && g_signal_handler_is_connected(color->parent, color->owner_handler))
        g_signal_handler_disconnect(color->parent, color->owner_handler);
    gint id;
    g_autoptr(JsonObject) values = NULL;
    Outcome outcome = helper_result(G_SUBPROCESS(process), result, &color->actions, &id, &values);
    GQuark (*error_quark)(void) = gtk_symbol("gtk_dialog_error_quark");
    RGBA response;
    if (cancellable && g_cancellable_is_cancelled(cancellable)) {
        g_task_return_new_error(task, error_quark(), 1, "%s", "The color dialog was cancelled");
    } else if (color->owner_closed) {
        g_task_return_new_error(task, error_quark(), 2, "%s", "The color dialog was dismissed");
    } else if (outcome == UNAVAILABLE) {
        ChooseColor original = gtk_symbol("gtk_color_dialog_choose_rgba");
        gpointer source = g_task_get_source_object(task);
        original(source, color->parent, &color->initial, cancellable, finish_stock_color,
                 g_steal_pointer(&task));
    } else if (outcome == ACCEPTED && decode_color(values, color->alpha, &response)) {
        RGBA *(*copy)(const RGBA *) = gtk_symbol("gdk_rgba_copy");
        GDestroyNotify release = gtk_symbol("gdk_rgba_free");
        g_task_return_pointer(task, copy(&response), release);
    } else {
        g_task_return_new_error(task, error_quark(), 2, "%s", "The color dialog was dismissed");
    }
}

void gtk_color_dialog_choose_rgba(gpointer dialog, gpointer parent, const RGBA *initial,
                                  GCancellable *cancellable, GAsyncReadyCallback callback, gpointer data) {
    ChooseColor original = gtk_symbol("gtk_color_dialog_choose_rgba");
    if (!original)
        return;
    if (g_strcmp0(g_getenv("PORTHOLE_NATIVE_UI_COLOR"), "1") != 0 ||
        !dialog || G_OBJECT_TYPE(dialog) != g_type_from_name("GtkColorDialog") || gtk_major() != 4 ||
        !initial || !gtk_symbol("gtk_color_dialog_choose_rgba_finish") || !gtk_symbol("gtk_dialog_error_quark") ||
        !gtk_symbol("gdk_rgba_copy") || !gtk_symbol("gdk_rgba_free")) {
        original(dialog, parent, initial, cancellable, callback, data);
        return;
    }
    gboolean modal, alpha;
    g_autofree gchar *title = NULL;
    g_object_get(dialog, "modal", &modal, "with-alpha", &alpha, "title", &title, NULL);
    g_autoptr(JsonNode) fields = modal ? encode_color(initial, alpha) : NULL;
    Color *color = g_new0(Color, 1);
    color->initial = *initial;
    color->alpha = alpha;
    color->actions.actions[color->actions.count++] = (Action){
        .id = 1, .label = button_label(g_dgettext("gtk40", "_Select"), TRUE), .default_action = TRUE, .enabled = TRUE,
    };
    color->actions.actions[color->actions.count++] = (Action){
        .id = 0, .label = button_label(g_dgettext("gtk40", "_Cancel"), TRUE), .cancel = TRUE, .enabled = TRUE,
    };
    g_autofree gchar *request = fields ? encode_request("color", parent, 4, title ? title : g_dgettext("gtk40", "Pick a Color"),
                                                       NULL, &color->actions, fields, NULL) : NULL;
    color->process = request ? start_helper() : NULL;
    if (!color->process) {
        free_color(color);
        original(dialog, parent, initial, cancellable, callback, data);
        return;
    }
    if (parent) {
        color->parent = g_object_ref(parent);
        color->owner_handler = g_signal_connect(parent, "unrealize", G_CALLBACK(close_color), color);
    }
    if (cancellable)
        color->cancel_handler = g_cancellable_connect(cancellable, G_CALLBACK(stop_alert), color->process, NULL);
    GTask *task = g_task_new(dialog, cancellable, callback, data);
    g_task_set_check_cancellable(task, FALSE);
    g_task_set_source_tag(task, (gpointer)&native_color_tag);
    g_task_set_task_data(task, color, free_color);
    g_subprocess_communicate_utf8_async(color->process, request, NULL, finish_color, task);
}

RGBA *gtk_color_dialog_choose_rgba_finish(gpointer dialog, GAsyncResult *result, GError **error) {
    if (G_IS_TASK(result) && g_task_is_valid(result, dialog) &&
        g_task_get_source_tag(G_TASK(result)) == &native_color_tag)
        return g_task_propagate_pointer(G_TASK(result), error);
    ChooseColorFinish original = gtk_symbol("gtk_color_dialog_choose_rgba_finish");
    return original ? original(dialog, result, error) : NULL;
}

#include "gtk-font-ui.inc"

/* GI and other module consumers can resolve symbols on a specific GTK handle. */
gboolean g_module_symbol(GModule *module, const gchar *name, gpointer *symbol) {
    gboolean (*original)(GModule *, const gchar *, gpointer *) = dlsym(RTLD_NEXT, "g_module_symbol");
    if (!original || !original(module, name, symbol))
        return FALSE;
#define REPLACE_HOOK(entry) if (g_str_equal(name, #entry)) { *symbol = entry; return TRUE; }
    REPLACE_HOOK(gtk_dialog_run)
    REPLACE_HOOK(gtk_alert_dialog_choose)
    REPLACE_HOOK(gtk_alert_dialog_choose_finish)
    REPLACE_HOOK(gtk_alert_dialog_show)
    REPLACE_HOOK(gtk_color_dialog_choose_rgba)
    REPLACE_HOOK(gtk_color_dialog_choose_rgba_finish)
    REPLACE_HOOK(gtk_font_dialog_choose_font)
    REPLACE_HOOK(gtk_font_dialog_choose_font_finish)
    REPLACE_HOOK(gtk_combo_box_popup)
    REPLACE_HOOK(gtk_combo_box_popdown)
    REPLACE_HOOK(gtk_menu_button_popup)
    REPLACE_HOOK(gtk_menu_button_popdown)
#undef REPLACE_HOOK
    return TRUE;
}
