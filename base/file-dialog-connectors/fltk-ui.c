/* Public FLTK 1.3 common dialog ABI. The stock implementation still owns
 * unsupported customizations and APIs that distinguish close from Escape. */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <gio/gio.h>
#include <json-glib/json-glib.h>
#include <stdarg.h>
#include <stdio.h>
#include <string.h>

#define CHOICE "_Z9fl_choicePKcS0_S0_S0_z"
#define INPUT "_Z8fl_inputPKcS0_z"

typedef enum { UI_UNAVAILABLE, UI_CANCELLED, UI_ACCEPTED } UIStatus;

typedef struct {
    gboolean done;
    gchar *output;
} Completion;

static gboolean presenting;
static gboolean customized;
static gchar *default_title;
static gchar *input_value;

static void *original(const char *name) {
    return dlsym(RTLD_NEXT, name);
}

static void text(JsonBuilder *builder, const char *key, const char *value) {
    json_builder_set_member_name(builder, key);
    json_builder_add_string_value(builder, value);
}

static void flag(JsonBuilder *builder, const char *key, gboolean value) {
    json_builder_set_member_name(builder, key);
    json_builder_add_boolean_value(builder, value);
}

static gboolean supported_text(const char *value) {
    return value && strlen(value) <= 4096 && g_utf8_validate(value, -1, NULL);
}

static gboolean supported_label(const char *value) {
    return !value || (*value && supported_text(value) && !strpbrk(value, "&@"));
}

static const char *string_member(JsonObject *object, const char *key) {
    JsonNode *value = json_object_get_member(object, key);
    return value && JSON_NODE_HOLDS_VALUE(value) && json_node_get_value_type(value) == G_TYPE_STRING
        ? json_node_get_string(value) : NULL;
}

static gboolean equals(const char *a, const char *b) {
    return g_strcmp0(a, b) == 0;
}

static void finish(GObject *source, GAsyncResult *result, gpointer context) {
    Completion *completion = context;
    g_subprocess_communicate_utf8_finish(G_SUBPROCESS(source), result, &completion->output, NULL, NULL);
    completion->done = TRUE;
}

static gchar *payload(const char *message, const char * const *buttons, const char *initial) {
    JsonBuilder *b = json_builder_new();
    json_builder_begin_object(b);
    text(b, "kind", initial ? "form" : "alert");
    text(b, "title", default_title && *default_title ? default_title : " ");
    text(b, "message", message);
    text(b, "scope", "application");
    json_builder_set_member_name(b, "fields");
    json_builder_begin_array(b);
    if (initial) {
        json_builder_begin_object(b);
        text(b, "id", "text");
        text(b, "label", "Text");
        text(b, "type", "text");
        text(b, "initial", initial);
        json_builder_end_object(b);
    }
    json_builder_end_array(b);
    json_builder_set_member_name(b, "actions");
    json_builder_begin_array(b);
    const int order[] = {1, 0, 2};
    const char *ids[] = {"0", "1", "2"};
    for (guint i = 0; i < G_N_ELEMENTS(order); ++i) {
        int index = order[i];
        if (!buttons[index]) continue;
        json_builder_begin_object(b);
        text(b, "id", ids[index]);
        text(b, "label", buttons[index]);
        flag(b, "default", index == 1 || (!buttons[1] && !buttons[2]));
        flag(b, "cancel", index == 0 && (buttons[1] || buttons[2]));
        json_builder_end_object(b);
    }
    json_builder_end_array(b);
    json_builder_end_object(b);
    JsonNode *node = json_builder_get_root(b);
    JsonGenerator *generator = json_generator_new();
    json_generator_set_root(generator, node);
    gchar *request = json_generator_to_data(generator, NULL);
    json_node_free(node);
    g_object_unref(generator);
    g_object_unref(b);
    return request;
}

static UIStatus present(const char *message, const char * const *buttons, const char *initial,
                        int *selected, gchar **value) {
    if (presenting) return UI_CANCELLED;
    double (*wait_for_fl)(double) = original("_ZN2Fl4waitEd");
    if (!wait_for_fl || customized || equals(g_getenv("PORTHOLE_NATIVE_UI"), "0") ||
        !supported_text(message) || strchr(message, '@') ||
        (default_title && !supported_text(default_title)) ||
        (initial && !supported_text(initial)) ||
        (!buttons[0] && !buttons[1] && !buttons[2])) return UI_UNAVAILABLE;
    for (int i = 0; i < 3; ++i)
        if (!supported_label(buttons[i])) return UI_UNAVAILABLE;
    const char *client = g_getenv("PORTHOLE_FILE_DIALOG_CLIENT");
    if (!client) client = "/usr/local/bin/porthole-file-dialog";
    if (!g_file_test(client, G_FILE_TEST_IS_REGULAR)) return UI_UNAVAILABLE;
    GSubprocess *process = g_subprocess_new(G_SUBPROCESS_FLAGS_STDIN_PIPE | G_SUBPROCESS_FLAGS_STDOUT_PIPE |
                                          G_SUBPROCESS_FLAGS_STDERR_SILENCE, NULL, "python3", client,
                                          "--native-ui", NULL);
    if (!process) return UI_UNAVAILABLE;

    presenting = TRUE;
    Completion completion = {0};
    GMainContext *context = g_main_context_new();
    gchar *request = payload(message, buttons, initial);
    g_main_context_push_thread_default(context);
    g_subprocess_communicate_utf8_async(process, request, NULL, finish, &completion);
    g_main_context_pop_thread_default(context);
    while (!completion.done) {
        while (g_main_context_pending(context)) g_main_context_iteration(context, FALSE);
        if (!completion.done && wait_for_fl(.01) <= 0) g_usleep(1000);
    }
    g_main_context_unref(context);
    g_free(request);
    presenting = FALSE;

    UIStatus status = UI_CANCELLED;
    JsonParser *parser = json_parser_new();
    if (completion.output && strlen(completion.output) <= 262144 &&
        json_parser_load_from_data(parser, completion.output, -1, NULL) &&
        JSON_NODE_HOLDS_OBJECT(json_parser_get_root(parser))) {
        JsonObject *reply = json_node_get_object(json_parser_get_root(parser));
        const char *outcome = string_member(reply, "outcome");
        if (equals(outcome, "unavailable")) status = UI_UNAVAILABLE;
        if (g_subprocess_get_successful(process) && equals(outcome, "accepted")) {
            const char *action = string_member(reply, "action_id");
            if (action && action[0] >= '0' && action[0] <= '2' && action[1] == '\0' &&
                buttons[action[0] - '0']) {
                *selected = action[0] - '0';
                status = UI_ACCEPTED;
                if (initial && *selected == 1) {
                    JsonNode *values = json_object_get_member(reply, "values");
                    const char *typed = values && JSON_NODE_HOLDS_OBJECT(values)
                        ? string_member(json_node_get_object(values), "text") : NULL;
                    if (supported_text(typed)) *value = g_strdup(typed);
                    else status = UI_CANCELLED;
                }
            }
        }
    }
    g_object_unref(parser);
    g_object_unref(process);
    g_free(completion.output);
    return status;
}

static const char *formatted(const char *format, va_list args, char buffer[1024]) {
    /* FLTK 1.3 limits formatted messages to 1023 bytes except for bare %s. */
    if (strcmp(format, "%s") == 0) return va_arg(args, const char *);
    buffer[0] = '\0';
    vsnprintf(buffer, 1024, format, args);
    return buffer;
}

int native_fltk_choice(const char *, const char *, const char *, const char *, ...) __asm__(CHOICE);
int native_fltk_choice(const char *format, const char *b0, const char *b1, const char *b2, ...) {
    if (!format || presenting) return 0;
    char buffer[1024];
    va_list args;
    va_start(args, b2);
    const char *message = formatted(format, args, buffer);
    va_end(args);
    const char *buttons[] = {b0, b1, b2};
    int selected = 0;
    UIStatus status = present(message, buttons, NULL, &selected, NULL);
    if (status == UI_UNAVAILABLE) {
        int (*stock)(const char *, const char *, const char *, const char *, ...) = original(CHOICE);
        return stock ? stock("%s", b0, b1, b2, message) : 0;
    }
    return status == UI_ACCEPTED ? selected : 0;
}

static const char *stock_label(const char *symbol, const char *fallback) {
    const char **label = original(symbol);
    return label && *label ? *label : fallback;
}

const char *native_fltk_input(const char *, const char *, ...) __asm__(INPUT);
const char *native_fltk_input(const char *format, const char *initial, ...) {
    if (!format || presenting) return NULL;
    char buffer[1024];
    va_list args;
    va_start(args, initial);
    const char *message = formatted(format, args, buffer);
    va_end(args);
    const char *buttons[] = {stock_label("fl_cancel", "Cancel"), stock_label("fl_ok", "OK"), NULL};
    int selected = 0;
    gchar *value = NULL;
    UIStatus status = present(message, buttons, initial ? initial : "", &selected, &value);
    g_free(input_value);
    input_value = value;
    if (status == UI_UNAVAILABLE) {
        const char *(*stock)(const char *, const char *, ...) = original(INPUT);
        return stock ? stock("%s", initial, message) : NULL;
    }
    return status == UI_ACCEPTED && selected == 1 ? input_value : NULL;
}

void native_fltk_default_title(const char *) __asm__("_Z24fl_message_title_defaultPKc");
void native_fltk_default_title(const char *title) {
    g_free(default_title);
    default_title = g_strdup(title);
    void (*stock)(const char *) = original("_Z24fl_message_title_defaultPKc");
    if (stock) stock(title);
}

void native_fltk_title(const char *) __asm__("_Z16fl_message_titlePKc");
void native_fltk_title(const char *title) {
    /* The one-shot title also applies to stock-only dialogs such as fl_password. */
    customized = TRUE;
    void (*stock)(const char *) = original("_Z16fl_message_titlePKc");
    if (stock) stock(title);
}

void *native_fltk_icon(void) __asm__("_Z15fl_message_iconv");
void *native_fltk_icon(void) {
    /* The returned FLTK widget is mutable and cannot be represented by v1. */
    customized = TRUE;
    void *(*stock)(void) = original("_Z15fl_message_iconv");
    return stock ? stock() : NULL;
}
