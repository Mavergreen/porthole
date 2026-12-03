/* GTK4 public color chooser fixture, linked against the runtime GTK SONAME. */
#include <gio/gio.h>
#include <string.h>

typedef struct { float red, green, blue, alpha; } RGBA;

extern void gtk_init(void);
extern gpointer gtk_window_new(void);
extern void gtk_window_present(gpointer);
extern void gtk_window_destroy(gpointer);
extern GListModel *gtk_window_get_toplevels(void);
extern gboolean gtk_widget_get_visible(gpointer);
extern gpointer gtk_color_dialog_new(void);
extern void gtk_color_dialog_set_title(gpointer, const gchar *);
extern void gtk_color_dialog_set_modal(gpointer, gboolean);
extern void gtk_color_dialog_set_with_alpha(gpointer, gboolean);
extern void gtk_color_dialog_choose_rgba(gpointer, gpointer, const RGBA *, GCancellable *, GAsyncReadyCallback, gpointer);
extern RGBA *gtk_color_dialog_choose_rgba_finish(gpointer, GAsyncResult *, GError **);
extern void gdk_rgba_free(RGBA *);
extern GQuark gtk_dialog_error_quark(void);
extern void gtk_dialog_response(gpointer, gint);

typedef struct {
    GMainLoop *loop;
    RGBA *color;
    GError *error;
    gboolean shown_stock;
    guint callbacks;
} Probe;

static void color_finished(GObject *dialog, GAsyncResult *result, gpointer data) {
    Probe *probe = data;
    probe->callbacks++;
    probe->color = gtk_color_dialog_choose_rgba_finish(dialog, result, &probe->error);
    g_main_loop_quit(probe->loop);
}

static gboolean respond_to_stock(gpointer data) {
    Probe *probe = data;
    GListModel *windows = gtk_window_get_toplevels();
    for (guint i = 0; i < g_list_model_get_n_items(windows); i++) {
        g_autoptr(GObject) window = g_list_model_get_item(windows, i);
        if (G_OBJECT_TYPE(window) == g_type_from_name("GtkColorChooserDialog") && gtk_widget_get_visible(window)) {
            probe->shown_stock = TRUE;
            gtk_dialog_response(window, -6);
            return G_SOURCE_REMOVE;
        }
    }
    return G_SOURCE_CONTINUE;
}

static gboolean cancel_color(gpointer data) {
    g_cancellable_cancel(data);
    return G_SOURCE_REMOVE;
}

static gboolean destroy_owner(gpointer data) {
    gtk_window_destroy(data);
    return G_SOURCE_REMOVE;
}

int main(int argc, char **argv) {
    if (argc != 2)
        return 10;
    gtk_init();
    const gchar *mode = argv[1];
    gboolean opaque = g_str_equal(mode, "opaque") || g_str_equal(mode, "invalid-alpha");
    gboolean stock = g_str_equal(mode, "stock") || g_str_equal(mode, "modeless") || g_str_equal(mode, "implicit");
    gboolean accepted = g_str_equal(mode, "accept") || g_str_equal(mode, "opaque");
    gboolean application_cancel = g_str_equal(mode, "cancel-app");
    gboolean owner_loss = g_str_equal(mode, "owner");
    gpointer owner = gtk_window_new();
    gtk_window_present(owner);
    g_autoptr(GObject) dialog = gtk_color_dialog_new();
    gtk_color_dialog_set_title(dialog, "Pick a test color");
    gtk_color_dialog_set_with_alpha(dialog, !opaque);
    gtk_color_dialog_set_modal(dialog, !g_str_equal(mode, "modeless"));
    g_autoptr(GCancellable) cancellable = g_cancellable_new();
    const RGBA initial = {12345.f / 65535.f, 23456.f / 65535.f, 34567.f / 65535.f, 45678.f / 65535.f};
    RGBA current = initial;
    g_autoptr(GMainLoop) loop = g_main_loop_new(NULL, FALSE);
    Probe probe = {.loop = loop};
    /* The stock timeout gives the test a bounded failure with no interposer. */
    guint stock_timer = g_timeout_add(500, respond_to_stock, &probe);
    if (application_cancel)
        g_timeout_add(100, cancel_color, cancellable);
    if (owner_loss)
        g_timeout_add(100, destroy_owner, owner);
    gtk_color_dialog_choose_rgba(dialog, owner, g_str_equal(mode, "implicit") ? NULL : &current,
                                 cancellable, color_finished, &probe);
    g_main_loop_run(loop);
    g_assert_cmpuint(probe.callbacks, ==, 1);
    g_assert_true(memcmp(&initial, &current, sizeof initial) == 0);
    g_assert_cmpint(probe.shown_stock, ==, stock);
    if (!probe.shown_stock)
        g_source_remove(stock_timer);
    if (accepted) {
        g_assert_no_error(probe.error);
        g_assert_nonnull(probe.color);
        g_assert_cmpfloat(probe.color->red, ==, 56789.f / 65535.f);
        g_assert_cmpfloat(probe.color->green, ==, 32100.f / 65535.f);
        g_assert_cmpfloat(probe.color->blue, ==, 1234.f / 65535.f);
        g_assert_cmpfloat(probe.color->alpha, ==, opaque ? 1.f : 24680.f / 65535.f);
        gdk_rgba_free(probe.color);
    } else {
        g_assert_null(probe.color);
        g_assert_error(probe.error, gtk_dialog_error_quark(), (application_cancel ? 1 : 2));
        g_clear_error(&probe.error);
    }
    if (!owner_loss)
        gtk_window_destroy(owner);
    return 0;
}
