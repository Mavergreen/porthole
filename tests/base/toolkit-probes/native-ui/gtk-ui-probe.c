/* Linked against exactly one runtime GTK major. The fixture needs no GTK SDK. */
#include <gio/gio.h>
#include <string.h>
#include <stdlib.h>

#if GTK_UI_PROBE_MAJOR < 4
extern void gtk_init(int *, char ***);
extern gpointer gtk_message_dialog_new(gpointer, int, int, int, const gchar *, ...);
extern void gtk_window_set_title(gpointer, const gchar *);
extern gpointer gtk_window_new(int);
extern void gtk_widget_show(gpointer);
extern void gtk_widget_destroy(gpointer);
extern gboolean gtk_widget_get_visible(gpointer);
extern gpointer gtk_dialog_add_button(gpointer, const gchar *, gint);
extern gpointer gtk_dialog_get_content_area(gpointer);
extern void gtk_dialog_set_default_response(gpointer, gint);
extern int gtk_dialog_run(gpointer);
extern void gtk_dialog_response(gpointer, gint);
extern gpointer gtk_entry_new(void);
extern void gtk_container_add(gpointer, gpointer);
extern gpointer gtk_combo_box_text_new(void);
extern void gtk_combo_box_text_append_text(gpointer, const gchar *);
extern void gtk_combo_box_popup(gpointer);
extern gint gtk_combo_box_get_active(gpointer);
extern void gtk_combo_box_set_active(gpointer, gint);

static int responses;
static void response_observed(gpointer dialog, gint response, gpointer ignored) {
    (void)dialog; (void)response; (void)ignored;
    ++responses;
}
static gboolean stock_response(gpointer dialog) {
    gtk_dialog_response(dialog, -18);
    return G_SOURCE_REMOVE;
}
static gboolean destroy_dialog(gpointer dialog) {
    gtk_widget_destroy(dialog);
    return G_SOURCE_REMOVE;
}
static gboolean end_combo(gpointer data) {
    g_main_loop_quit(data);
    return G_SOURCE_REMOVE;
}

int main(int argc, char **argv) {
    if (argc != 2) return 10;
    gtk_init(&argc, &argv);
    const gchar *mode = argv[1];
    gpointer parent = gtk_window_new(0);
    gtk_widget_show(parent);
    // Let Xpra register the newly mapped toplevel before invoking a window-modal API.
    GMainLoop *mapping = g_main_loop_new(NULL, FALSE);
    g_timeout_add(200, end_combo, mapping);
    g_main_loop_run(mapping);
    g_main_loop_unref(mapping);
    if (g_str_equal(mode, "combo")) {
        gpointer combo = gtk_combo_box_text_new();
        gtk_container_add(parent, combo);
        gtk_combo_box_text_append_text(combo, "PDF");
        gtk_combo_box_text_append_text(combo, "PDF");
        gtk_combo_box_set_active(combo, 0);
        gtk_widget_show(combo);
        gtk_combo_box_popup(combo);
        GMainLoop *loop = g_main_loop_new(NULL, FALSE);
        g_timeout_add(800, end_combo, loop);
        g_main_loop_run(loop);
        g_main_loop_unref(loop);
        g_assert_cmpint(gtk_combo_box_get_active(combo), ==, 1);
        gtk_widget_destroy(parent);
        return 0;
    }
    gpointer dialog = gtk_message_dialog_new(parent, 1, 2, 0, "Export this item?");
    gtk_window_set_title(dialog, "Export");
    gtk_dialog_add_button(dialog, "_Cancel", -6);
    gtk_dialog_add_button(dialog, "_Export", -8);
    gtk_dialog_set_default_response(dialog, -8);
    g_signal_connect(dialog, "response", G_CALLBACK(response_observed), NULL);
    if (g_str_equal(mode, "custom")) {
        gpointer entry = gtk_entry_new();
        gtk_container_add(gtk_dialog_get_content_area(dialog), entry);
        gtk_widget_show(entry);
    }
    if (g_str_equal(mode, "destroy")) g_timeout_add(75, destroy_dialog, dialog);
    guint stock = 0;
    if (g_str_equal(mode, "stock") || g_str_equal(mode, "custom") || g_str_equal(mode, "accept"))
        stock = g_timeout_add(g_str_equal(mode, "accept") ? 3000 : 200, stock_response, dialog);
    gint answer = gtk_dialog_run(dialog);
    if (g_str_equal(mode, "destroy")) {
        g_assert_cmpint(answer, ==, -1);
        g_assert_cmpint(responses, ==, 0);
    } else if (g_str_equal(mode, "stock") || g_str_equal(mode, "custom")) {
        g_assert_cmpint(answer, ==, -18);
        g_assert_cmpint(responses, ==, 1);
        gtk_widget_destroy(dialog);
    } else if (g_str_equal(mode, "cancel")) {
        g_assert_cmpint(answer, ==, -6);
        g_assert_cmpint(responses, ==, 1);
        gtk_widget_destroy(dialog);
    } else {
        g_assert_cmpint(answer, ==, -8);
        g_assert_cmpint(responses, ==, 1);
        g_assert_false(gtk_widget_get_visible(dialog));
        if (stock) g_source_remove(stock);
        g_assert_cmpint(gtk_dialog_run(dialog), ==, -8);
        g_assert_cmpint(responses, ==, 2);
        gtk_widget_destroy(dialog);
    }
    gtk_widget_destroy(parent);
    return 0;
}
#else
extern void gtk_init(void);
extern gpointer gtk_alert_dialog_new(const gchar *, ...);
extern void gtk_alert_dialog_set_buttons(gpointer, const gchar *const *);
extern void gtk_alert_dialog_set_default_button(gpointer, gint);
extern void gtk_alert_dialog_set_cancel_button(gpointer, gint);
extern void gtk_alert_dialog_choose(gpointer, gpointer, GCancellable *, GAsyncReadyCallback, gpointer);
extern gint gtk_alert_dialog_choose_finish(gpointer, GAsyncResult *, GError **);
extern GQuark gtk_dialog_error_quark(void);
extern gpointer gtk_window_new(void);
extern void gtk_window_present(gpointer);
extern void gtk_window_destroy(gpointer);
extern gpointer gtk_dialog_new(void);
extern void gtk_window_set_child(gpointer, gpointer);
extern void gtk_window_set_transient_for(gpointer, gpointer);
extern gpointer gtk_application_new(const gchar *, GApplicationFlags);
extern gpointer gtk_application_window_new(gpointer);
extern gpointer gtk_menu_button_new(void);
extern void gtk_menu_button_set_menu_model(gpointer, GMenuModel *);
extern void gtk_menu_button_popup(gpointer);
extern gboolean gtk_widget_get_visible(gpointer);
extern GListModel *gtk_window_get_toplevels(void);
extern void gtk_dialog_response(gpointer, gint);

static gint answer;
static GError *failure;
static GMainLoop *loop;

static void completed(GObject *alert, GAsyncResult *result, gpointer ignored) {
    (void)ignored;
    answer = gtk_alert_dialog_choose_finish(alert, result, &failure);
    g_main_loop_quit(loop);
}

static gboolean cancel_request(gpointer cancellable) {
    g_cancellable_cancel(cancellable);
    return G_SOURCE_REMOVE;
}

static gboolean destroy_window(gpointer window) {
    gtk_window_destroy(window);
    return G_SOURCE_REMOVE;
}

static gboolean respond_to_stock(gpointer finished) {
    GListModel *windows = gtk_window_get_toplevels();
    for (guint i = 0; i < g_list_model_get_n_items(windows); i++) {
        g_autoptr(GObject) window = g_list_model_get_item(windows, i);
        if (G_OBJECT_TYPE(window) == g_type_from_name("GtkMessageDialog") && gtk_widget_get_visible(window)) {
            gtk_dialog_response(window, 1);
            *(gboolean *)finished = TRUE;
            return G_SOURCE_REMOVE;
        }
    }
    return G_SOURCE_CONTINUE;
}

static gboolean end_menu(gpointer data) {
    g_main_loop_quit(data);
    return G_SOURCE_REMOVE;
}

static void menu_selected(GSimpleAction *action, GVariant *parameter, gpointer cookie) {
    (void)parameter;
    *(const gchar **)cookie = g_action_get_name(G_ACTION(action));
}

static void test_menu(const gchar *mode) {
    g_autoptr(GApplication) application = gtk_application_new("org.porthole.Probe", G_APPLICATION_NON_UNIQUE);
    g_assert_true(g_application_register(application, NULL, NULL));
    gpointer owner = gtk_application_window_new(application);
    gpointer menu = gtk_menu_button_new();
    gtk_window_set_child(owner, menu);
    const gchar *selected = NULL;
    g_autoptr(GSimpleAction) a = g_simple_action_new("first", NULL);
    g_autoptr(GSimpleAction) b = g_simple_action_new("second", NULL);
    g_autoptr(GSimpleAction) c = g_simple_action_new("disabled", NULL);
    g_simple_action_set_enabled(c, FALSE);
    g_signal_connect(a, "activate", G_CALLBACK(menu_selected), &selected);
    g_signal_connect(b, "activate", G_CALLBACK(menu_selected), &selected);
    g_signal_connect(c, "activate", G_CALLBACK(menu_selected), &selected);
    g_action_map_add_action(G_ACTION_MAP(owner), G_ACTION(a));
    g_action_map_add_action(G_ACTION_MAP(owner), G_ACTION(b));
    g_action_map_add_action(G_ACTION_MAP(owner), G_ACTION(c));
    g_autoptr(GMenu) entries = g_menu_new();
    g_menu_append(entries, "PDF", "win.first");
    g_menu_append(entries, "PDF", "win.second");
    g_menu_append(entries, "Unavailable", "win.disabled");
    gtk_menu_button_set_menu_model(menu, G_MENU_MODEL(entries));
    gtk_window_present(owner);
    g_autoptr(GMainLoop) menu_loop = g_main_loop_new(NULL, FALSE);
    for (guint i = 0; i < 2; i++) {
        selected = NULL;
        gtk_menu_button_popup(menu);
        g_timeout_add(800, end_menu, menu_loop);
        g_main_loop_run(menu_loop);
        g_assert_cmpstr(selected, ==, g_str_equal(mode, "menu-disabled") ? NULL : "second");
    }
    gtk_window_destroy(owner);
}

int main(int argc, char **argv) {
    if (argc != 2) return 10;
    gtk_init();
    const gchar *mode = argv[1];
    if (g_str_has_prefix(mode, "menu")) {
        test_menu(mode);
        return 0;
    }
    gpointer parent = gtk_window_new();
    gtk_window_present(parent);
    if (g_str_equal(mode, "custom")) {
        gpointer custom = gtk_dialog_new();
        gtk_window_set_transient_for(custom, parent);
        gtk_window_present(custom);
        g_assert_true(gtk_widget_get_visible(custom));
        gtk_window_destroy(custom);
        gtk_window_destroy(parent);
        return 0;
    }
    gpointer alert = gtk_alert_dialog_new("Export this item?");
    const gchar *buttons[] = {"_Cancel", "_Export", NULL};
    if (!g_str_equal(mode, "default")) {
        gtk_alert_dialog_set_buttons(alert, buttons);
        gtk_alert_dialog_set_default_button(alert, 1);
        gtk_alert_dialog_set_cancel_button(alert, 0);
    }
    GCancellable *cancellable = g_cancellable_new();
    if (g_str_equal(mode, "destroy")) g_timeout_add(75, cancel_request, cancellable);
    if (g_str_equal(mode, "owner")) g_timeout_add(75, destroy_window, parent);
    gboolean stock_visible = FALSE;
    if (g_str_equal(mode, "stock")) g_timeout_add(50, respond_to_stock, &stock_visible);
    loop = g_main_loop_new(NULL, FALSE);
    gtk_alert_dialog_choose(alert, parent, cancellable, completed, NULL);
    g_main_loop_run(loop);
    if (g_str_equal(argv[1], "destroy")) {
        g_assert_cmpint(answer, ==, -1);
        g_assert_error(failure, gtk_dialog_error_quark(), 1);
    } else if (g_str_equal(mode, "owner")) {
        g_assert_cmpint(answer, ==, -1);
        g_assert_error(failure, gtk_dialog_error_quark(), 2);
    } else {
        g_assert_no_error(failure);
        g_assert_cmpint(answer, ==, (g_str_equal(mode, "cancel") || g_str_equal(mode, "default")) ? 0 : 1);
    }
    if (g_str_equal(mode, "stock")) g_assert_true(stock_visible);
    g_clear_error(&failure);
    g_main_loop_unref(loop);
    g_object_unref(cancellable);
    g_object_unref(alert);
    if (!g_str_equal(mode, "owner")) gtk_window_destroy(parent);
    return 0;
}
#endif
