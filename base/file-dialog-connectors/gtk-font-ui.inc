/* GTK4 async, static system faces only. Fontconfig identifies the actual
 * renderer face, since Pango can silently map an unknown description. */
typedef struct _PangoFontDescription FontDescription;
typedef void (*ChooseFont)(gpointer, gpointer, FontDescription *, GCancellable *,
                           GAsyncReadyCallback, gpointer);
typedef FontDescription *(*ChooseFontFinish)(gpointer, GAsyncResult *, GError **);

enum { FONT_MIN = 1024, FONT_MAX = 512 * 1024, MAX_FONT_FACES = 128, FONT_SIZE_MASK = 1 << 5 };

typedef struct {
    gpointer (*context)(gpointer);
    gpointer (*font_map)(gpointer);
    gpointer (*default_map)(void);
    void (*families)(gpointer, gpointer **, gint *);
    void (*faces)(gpointer, gpointer **, gint *);
    gboolean (*variable)(gpointer);
    gboolean (*synthesized)(gpointer);
    const gchar *(*family_name)(gpointer);
    const gchar *(*face_name)(gpointer);
    FontDescription *(*describe_face)(gpointer);
    FontDescription *(*describe_font)(gpointer);
    FontDescription *(*copy)(const FontDescription *);
    void (*release)(FontDescription *);
    const gchar *(*variations)(const FontDescription *);
    gboolean (*absolute)(const FontDescription *);
    gint (*size)(const FontDescription *);
    void (*set_size)(FontDescription *, gint);
    void (*unset_fields)(FontDescription *, guint);
    gboolean (*equal)(const FontDescription *, const FontDescription *);
    gpointer (*load)(gpointer, const FontDescription *);
    GType (*fc_type)(void);
    gpointer (*pattern)(gpointer);
    gint (*pattern_string)(gpointer, const gchar *, gint, guchar **);
} FontAPI;

static gboolean load_font_api(FontAPI *api) {
#define FONT_FUNCTION(field, symbol) do { api->field = gtk_symbol(symbol); if (!api->field) return FALSE; } while (0)
    FONT_FUNCTION(context, "gtk_widget_get_pango_context");
    FONT_FUNCTION(font_map, "pango_context_get_font_map");
    FONT_FUNCTION(default_map, "pango_cairo_font_map_get_default");
    FONT_FUNCTION(families, "pango_font_map_list_families");
    FONT_FUNCTION(faces, "pango_font_family_list_faces");
    FONT_FUNCTION(variable, "pango_font_family_is_variable");
    FONT_FUNCTION(synthesized, "pango_font_face_is_synthesized");
    FONT_FUNCTION(family_name, "pango_font_family_get_name");
    FONT_FUNCTION(face_name, "pango_font_face_get_face_name");
    FONT_FUNCTION(describe_face, "pango_font_face_describe");
    FONT_FUNCTION(describe_font, "pango_font_describe");
    FONT_FUNCTION(copy, "pango_font_description_copy");
    FONT_FUNCTION(release, "pango_font_description_free");
    FONT_FUNCTION(variations, "pango_font_description_get_variations");
    FONT_FUNCTION(absolute, "pango_font_description_get_size_is_absolute");
    FONT_FUNCTION(size, "pango_font_description_get_size");
    FONT_FUNCTION(set_size, "pango_font_description_set_size");
    FONT_FUNCTION(unset_fields, "pango_font_description_unset_fields");
    FONT_FUNCTION(equal, "pango_font_description_equal");
    FONT_FUNCTION(load, "pango_context_load_font");
    FONT_FUNCTION(fc_type, "pango_fc_font_get_type");
    FONT_FUNCTION(pattern, "pango_fc_font_get_pattern");
    FONT_FUNCTION(pattern_string, "FcPatternGetString");
#undef FONT_FUNCTION
    return TRUE;
}

typedef struct {
    FontAPI api;
    GObject *owner;
    GObject *context;
    GSubprocess *process;
    GHashTable *faces;
    FontDescription *initial;
    Actions actions;
    gulong owner_handler;
    gulong cancel_handler;
    gboolean owner_closed;
} FontRun;

static const gchar native_font_tag;

static void free_font_run(gpointer data) {
    FontRun *run = data;
    clear_actions(&run->actions);
    g_clear_object(&run->owner);
    g_clear_object(&run->context);
    g_clear_object(&run->process);
    g_clear_pointer(&run->faces, g_hash_table_unref);
    if (run->initial)
        run->api.release(run->initial);
    g_free(run);
}

static gchar *font_postscript(FontRun *run, const FontDescription *description) {
    g_autoptr(GObject) loaded = run->api.load(run->context, description);
    if (!loaded || !g_type_check_instance_is_a((GTypeInstance *)loaded, run->api.fc_type()))
        return NULL;
    FontDescription *actual = run->api.describe_font(loaded);
    if (!actual)
        return NULL;
    FontDescription *expected = run->api.copy(description);
    run->api.unset_fields(actual, FONT_SIZE_MASK);
    run->api.unset_fields(expected, FONT_SIZE_MASK);
    gboolean same = run->api.equal(actual, expected);
    run->api.release(actual);
    run->api.release(expected);
    if (!same)
        return NULL;
    gpointer pattern = run->api.pattern(loaded);
    guchar *name = NULL;
    if (!pattern || run->api.pattern_string(pattern, "postscriptname", 0, &name) != 0 || !name ||
        !*name || strlen((const gchar *)name) > 128)
        return NULL;
    for (const guchar *c = name; *c; c++)
        if (!g_ascii_isalnum(*c) && *c != '.' && *c != '_' && *c != '-')
            return NULL;
    return g_strdup((const gchar *)name);
}

static gboolean add_font_option(FontRun *run, JsonBuilder *fields, JsonBuilder *names,
                                FontDescription *description, FontDescription *initial_face,
                                const gchar *label, const gchar *initial_name, gboolean *matched) {
    run->api.unset_fields(description, FONT_SIZE_MASK);
    gboolean initial = run->api.equal(description, initial_face);
    run->api.set_size(description, run->api.size(run->initial));
    g_autofree gchar *name = font_postscript(run, description);
    if (!name || (g_str_equal(name, initial_name) && !initial) || g_hash_table_contains(run->faces, name)) {
        run->api.release(description);
        return TRUE;
    }
    if (g_hash_table_size(run->faces) >= MAX_FONT_FACES) {
        run->api.release(description);
        return FALSE;
    }
    *matched |= initial && g_str_equal(name, initial_name);
    json_builder_begin_object(fields);
    add_string(fields, "id", name);
    add_string(fields, "label", label);
    json_builder_end_object(fields);
    add_string(names, name, name);
    g_hash_table_insert(run->faces, g_steal_pointer(&name), description);
    return TRUE;
}

static gboolean font_options(FontRun *run, JsonBuilder *fields, JsonBuilder *names, const gchar *initial_name) {
    gpointer map = run->api.font_map(run->context);
    g_autofree gpointer *families = NULL;
    gint count;
    run->api.families(map, &families, &count);
    FontDescription *initial_face = run->api.copy(run->initial);
    run->api.unset_fields(initial_face, FONT_SIZE_MASK);
    gboolean matched = FALSE, valid = TRUE;
    for (gint i = 0; i < count && valid; i++) {
        if (run->api.variable(families[i]))
            continue;
        g_autofree gpointer *faces = NULL;
        gint face_count;
        run->api.faces(families[i], &faces, &face_count);
        for (gint j = 0; j < face_count && valid; j++) {
            if (run->api.synthesized(faces[j]))
                continue;
            FontDescription *description = run->api.describe_face(faces[j]);
            const gchar *style = run->api.face_name(faces[j]);
            const gchar *family = run->api.family_name(families[i]);
            if (!description)
                continue;
            if (!style || !family || !g_utf8_validate(style, -1, NULL) || !g_utf8_validate(family, -1, NULL)) {
                run->api.release(description);
                continue;
            }
            g_autofree gchar *label = g_strdup_printf("%s — %s", family, style);
            valid = add_font_option(run, fields, names, description, initial_face, label, initial_name, &matched);
        }
    }
    run->api.release(initial_face);
    return valid && matched;
}

static gchar *font_request(FontRun *run, const gchar *title) {
    g_autofree gchar *initial_name = font_postscript(run, run->initial);
    if (!initial_name)
        return NULL;
    g_autoptr(JsonBuilder) fields = json_builder_new();
    g_autoptr(JsonBuilder) names = json_builder_new();
    json_builder_begin_object(names);
    json_builder_begin_array(fields);
    json_builder_begin_object(fields);
    add_string(fields, "id", "face");
    add_string(fields, "label", g_dgettext("gtk40", "Font"));
    add_string(fields, "type", "choice");
    add_string(fields, "initial", initial_name);
    json_builder_set_member_name(fields, "options");
    json_builder_begin_array(fields);
    if (!font_options(run, fields, names, initial_name))
        return NULL;
    json_builder_end_array(fields);
    json_builder_end_object(fields);
    json_builder_begin_object(fields);
    add_string(fields, "id", "size");
    add_string(fields, "label", g_dgettext("gtk40", "Size"));
    add_string(fields, "type", "integer");
    json_builder_set_member_name(fields, "initial");
    json_builder_add_int_value(fields, run->api.size(run->initial));
    json_builder_set_member_name(fields, "min");
    json_builder_add_int_value(fields, FONT_MIN);
    json_builder_set_member_name(fields, "max");
    json_builder_add_int_value(fields, FONT_MAX);
    json_builder_end_object(fields);
    json_builder_end_array(fields);
    json_builder_end_object(names);
    g_autoptr(JsonNode) field_list = json_builder_get_root(fields);
    g_autoptr(JsonNode) postscript_names = json_builder_get_root(names);
    return encode_request("font", run->owner, 4, title, NULL, &run->actions, field_list, postscript_names);
}

static FontDescription *font_selection(FontRun *run, JsonObject *values) {
    if (!values || json_object_get_size(values) != 2)
        return NULL;
    const gchar *name = member_string(values, "face");
    JsonNode *size = json_object_get_member(values, "size");
    if (!name || !size || !JSON_NODE_HOLDS_VALUE(size) || json_node_get_value_type(size) != G_TYPE_INT64)
        return NULL;
    gint64 points = json_node_get_int(size);
    FontDescription *offered = g_hash_table_lookup(run->faces, name);
    if (!offered || points < FONT_MIN || points > FONT_MAX)
        return NULL;
    FontDescription *chosen = run->api.copy(offered);
    run->api.set_size(chosen, (gint)points);
    g_autofree gchar *resolved = font_postscript(run, chosen);
    if (!resolved || !g_str_equal(resolved, name)) {
        run->api.release(chosen);
        return NULL;
    }
    return chosen;
}

static void close_font(gpointer widget, gpointer data) {
    (void)widget;
    FontRun *run = data;
    run->owner_closed = TRUE;
    g_subprocess_force_exit(run->process);
}

static void finish_stock_font(GObject *source, GAsyncResult *result, gpointer data) {
    g_autoptr(GTask) task = data;
    FontRun *run = g_task_get_task_data(task);
    ChooseFontFinish finish = gtk_symbol("gtk_font_dialog_choose_font_finish");
    GError *error = NULL;
    FontDescription *response = finish(source, result, &error);
    if (error)
        g_task_return_error(task, error);
    else
        g_task_return_pointer(task, response, (GDestroyNotify)run->api.release);
}

static void finish_font(GObject *process, GAsyncResult *result, gpointer data) {
    g_autoptr(GTask) task = data;
    FontRun *run = g_task_get_task_data(task);
    GCancellable *cancellable = g_task_get_cancellable(task);
    if (run->cancel_handler)
        g_cancellable_disconnect(cancellable, run->cancel_handler);
    if (g_signal_handler_is_connected(run->owner, run->owner_handler))
        g_signal_handler_disconnect(run->owner, run->owner_handler);
    gint id;
    g_autoptr(JsonObject) values = NULL;
    Outcome outcome = helper_result(G_SUBPROCESS(process), result, &run->actions, &id, &values);
    GQuark (*error_quark)(void) = gtk_symbol("gtk_dialog_error_quark");
    if (cancellable && g_cancellable_is_cancelled(cancellable)) {
        g_task_return_new_error(task, error_quark(), 1, "%s", "The font dialog was cancelled");
    } else if (run->owner_closed) {
        g_task_return_new_error(task, error_quark(), 2, "%s", "The font dialog was dismissed");
    } else if (outcome == UNAVAILABLE) {
        ChooseFont original = gtk_symbol("gtk_font_dialog_choose_font");
        gpointer source = g_task_get_source_object(task);
        original(source, run->owner, run->initial, cancellable, finish_stock_font, g_steal_pointer(&task));
    } else {
        FontDescription *selected = outcome == ACCEPTED ? font_selection(run, values) : NULL;
        if (selected)
            g_task_return_pointer(task, selected, (GDestroyNotify)run->api.release);
        else
            g_task_return_new_error(task, error_quark(), 2, "%s", "The font dialog was dismissed");
    }
}

static FontRun *prepare_font(gpointer dialog, gpointer owner, FontDescription *initial, gchar **title) {
    if (g_strcmp0(g_getenv("PORTHOLE_NATIVE_UI_FONT"), "1") != 0 ||
        !dialog || G_OBJECT_TYPE(dialog) != g_type_from_name("GtkFontDialog") || !initial ||
        gtk_major() != 4 || !window_xid(owner, 4) || !gtk_symbol("gtk_font_dialog_choose_font_finish") ||
        !gtk_symbol("gtk_dialog_error_quark"))
        return NULL;
    gboolean modal;
    g_autoptr(GObject) filter = NULL, map = NULL;
    gpointer (*language)(gpointer) = gtk_symbol("gtk_font_dialog_get_language");
    g_object_get(dialog, "modal", &modal, "filter", &filter, "font-map", &map, "title", title, NULL);
    gpointer (*default_language)(void) = gtk_symbol("pango_language_get_default");
    if (!modal || filter || map || !language || !default_language ||
        (language(dialog) && language(dialog) != default_language()))
        return NULL;
    FontAPI api;
    if (!load_font_api(&api) || api.absolute(initial) || api.variations(initial) ||
        api.size(initial) < FONT_MIN || api.size(initial) > FONT_MAX)
        return NULL;
    gpointer context = api.context(owner);
    if (!context || api.font_map(context) != api.default_map())
        return NULL;
    FontRun *run = g_new0(FontRun, 1);
    run->api = api;
    run->owner = g_object_ref(owner);
    run->context = g_object_ref(context);
    run->initial = api.copy(initial);
    run->faces = g_hash_table_new_full(g_str_hash, g_str_equal, g_free, (GDestroyNotify)api.release);
    run->actions.actions[run->actions.count++] = (Action){
        .id = 1, .label = button_label(g_dgettext("gtk40", "_Select"), TRUE), .default_action = TRUE, .enabled = TRUE,
    };
    run->actions.actions[run->actions.count++] = (Action){
        .id = 0, .label = button_label(g_dgettext("gtk40", "_Cancel"), TRUE), .cancel = TRUE, .enabled = TRUE,
    };
    return run;
}

void gtk_font_dialog_choose_font(gpointer dialog, gpointer owner, FontDescription *initial,
                                 GCancellable *cancellable, GAsyncReadyCallback callback, gpointer data) {
    ChooseFont original = gtk_symbol("gtk_font_dialog_choose_font");
    if (!original)
        return;
    g_autofree gchar *title = NULL;
    FontRun *run = prepare_font(dialog, owner, initial, &title);
    if (run) {
        g_autofree gchar *request = font_request(run, title ? title : g_dgettext("gtk40", "Pick a Font"));
        run->process = request ? start_helper() : NULL;
        if (run->process) {
            run->owner_handler = g_signal_connect(owner, "unrealize", G_CALLBACK(close_font), run);
            if (cancellable)
                run->cancel_handler = g_cancellable_connect(cancellable, G_CALLBACK(stop_alert), run->process, NULL);
            GTask *task = g_task_new(dialog, cancellable, callback, data);
            g_task_set_check_cancellable(task, FALSE);
            g_task_set_source_tag(task, (gpointer)&native_font_tag);
            g_task_set_task_data(task, run, free_font_run);
            g_subprocess_communicate_utf8_async(run->process, request, NULL, finish_font, task);
            return;
        }
        free_font_run(run);
    }
    original(dialog, owner, initial, cancellable, callback, data);
}

FontDescription *gtk_font_dialog_choose_font_finish(gpointer dialog, GAsyncResult *result, GError **error) {
    if (G_IS_TASK(result) && g_task_is_valid(result, dialog) &&
        g_task_get_source_tag(G_TASK(result)) == &native_font_tag)
        return g_task_propagate_pointer(G_TASK(result), error);
    ChooseFontFinish original = gtk_symbol("gtk_font_dialog_choose_font_finish");
    return original ? original(dialog, result, error) : NULL;
}
