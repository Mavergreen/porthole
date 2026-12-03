/* GTK4 font fixture, linked to the installed runtime without GTK SDK headers. */
#include <gio/gio.h>
#include <string.h>

typedef struct _PangoFontDescription Font;
extern void gtk_init(void);
extern gpointer gtk_window_new(void);
extern void gtk_window_present(gpointer);
extern void gtk_window_destroy(gpointer);
extern GListModel *gtk_window_get_toplevels(void);
extern gpointer gtk_widget_get_pango_context(gpointer);
extern gboolean gtk_widget_get_visible(gpointer);
extern gpointer gtk_font_dialog_new(void);
extern void gtk_font_dialog_set_modal(gpointer, gboolean);
extern void gtk_font_dialog_choose_font(gpointer, gpointer, Font *, GCancellable *, GAsyncReadyCallback, gpointer);
extern Font *gtk_font_dialog_choose_font_finish(gpointer, GAsyncResult *, GError **);
extern GQuark gtk_dialog_error_quark(void);
extern void gtk_dialog_response(gpointer, gint);
extern Font *pango_font_description_from_string(const gchar *);
extern void pango_font_description_free(Font *);
extern const gchar *pango_font_description_get_family(const Font *);
extern gint pango_font_description_get_style(const Font *);
extern gint pango_font_description_get_weight(const Font *);
extern gint pango_font_description_get_size(const Font *);
extern gboolean pango_font_description_equal(const Font *, const Font *);
extern gpointer pango_context_load_font(gpointer, const Font *);
extern Font *pango_font_describe(gpointer);

typedef struct {
    GMainLoop *loop;
    Font *selected;
    GError *error;
    gboolean stock;
} Probe;

static void chosen(GObject *dialog, GAsyncResult *result, gpointer data) {
    Probe *probe = data;
    probe->selected = gtk_font_dialog_choose_font_finish(dialog, result, &probe->error);
    g_main_loop_quit(probe->loop);
}

static gboolean dismiss_stock(gpointer data) {
    Probe *probe = data;
    GListModel *windows = gtk_window_get_toplevels();
    for (guint i = 0; i < g_list_model_get_n_items(windows); i++) {
        g_autoptr(GObject) window = g_list_model_get_item(windows, i);
        if (G_OBJECT_TYPE(window) == g_type_from_name("GtkFontChooserDialog") && gtk_widget_get_visible(window)) {
            probe->stock = TRUE;
            gtk_dialog_response(window, -6);
            return G_SOURCE_REMOVE;
        }
    }
    return G_SOURCE_CONTINUE;
}

static gboolean destroy_owner(gpointer data) {
    gtk_window_destroy(data);
    return G_SOURCE_REMOVE;
}

static gboolean cancel_request(gpointer data) {
    g_cancellable_cancel(data);
    return G_SOURCE_REMOVE;
}

int main(int argc, char **argv) {
    if (argc != 2)
        return 10;
    gtk_init();
    const gchar *mode = argv[1];
    gboolean missing = g_str_equal(mode, "missing");
    gboolean modeless = g_str_equal(mode, "modeless");
    gboolean owner_loss = g_str_equal(mode, "owner");
    gboolean app_cancel = g_str_equal(mode, "app-cancel");
    gboolean stock = missing || modeless || g_str_equal(mode, "disabled") || g_str_equal(mode, "stock");
    const gchar *original = missing ? "Nonexistent Porthole Font 13" : "Nimbus Sans 13";
    Font *initial = pango_font_description_from_string(original);
    Font *snapshot = pango_font_description_from_string(original);
    gpointer owner = gtk_window_new();
    gtk_window_present(owner);
    g_autoptr(GObject) dialog = gtk_font_dialog_new();
    gtk_font_dialog_set_modal(dialog, !modeless);
    g_autoptr(GMainLoop) loop = g_main_loop_new(NULL, FALSE);
    Probe probe = {.loop = loop};
    guint timeout = g_timeout_add(600, dismiss_stock, &probe);
    g_autoptr(GCancellable) cancellable = g_cancellable_new();
    if (owner_loss)
        g_timeout_add(150, destroy_owner, owner);
    if (app_cancel)
        g_timeout_add(150, cancel_request, cancellable);
    gtk_font_dialog_choose_font(dialog, owner, initial, cancellable, chosen, &probe);
    g_main_loop_run(loop);
    g_assert_true(pango_font_description_equal(initial, snapshot));
    g_assert_cmpint(probe.stock, ==, stock);
    if (!probe.stock)
        g_source_remove(timeout);
    if (g_str_equal(mode, "accept")) {
        g_assert_no_error(probe.error);
        g_assert_nonnull(probe.selected);
        g_assert_cmpint(pango_font_description_get_size(probe.selected), ==, 14848);
        g_assert_cmpstr(pango_font_description_get_family(probe.selected), ==, "Nimbus Sans");
        g_assert_cmpint(pango_font_description_get_weight(probe.selected), ==, 700);
        g_assert_cmpint(pango_font_description_get_style(probe.selected), ==, 2);
        g_autoptr(GObject) font = pango_context_load_font(gtk_widget_get_pango_context(owner), probe.selected);
        g_assert_nonnull(font);
        Font *actual = pango_font_describe(font);
        g_assert_cmpstr(pango_font_description_get_family(actual), ==, "Nimbus Sans");
        g_assert_cmpint(pango_font_description_get_style(actual), ==, 2);
        g_assert_cmpint(pango_font_description_get_weight(actual), ==, 700);
        pango_font_description_free(actual);
        pango_font_description_free(probe.selected);
    } else {
        g_assert_null(probe.selected);
        g_assert_error(probe.error, gtk_dialog_error_quark(), (app_cancel ? 1 : 2));
        g_clear_error(&probe.error);
    }
    pango_font_description_free(initial);
    pango_font_description_free(snapshot);
    if (!owner_loss)
        gtk_window_destroy(owner);
    return 0;
}
