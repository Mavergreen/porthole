#include <stdint.h>

/* Qt 5 distributions can bind QWidget vtables locally. Static public calls
 * remain interposable at their exported symbols and use the matching major
 * helper to construct and read Qt objects. */
static _Thread_local unsigned qt_ui_stock_depth;

static bool qt_native_ui_exec(int major, void *object, int *result)
{
    if (qt_ui_stock_depth)
        return false;
    bool (*adapter)(void *, int *) = helper(major, "porthole_qt_ui_dialog_exec");
    return adapter && adapter(object, result);
}

/* Qt 4 QFlags has a nontrivial copy constructor and passes its storage by
 * reference. Qt 5 and 6 pass the inline integer in the same argument slot. */
static int qt_ui_flags(int major, uintptr_t argument)
{
    return major == 4 ? *(const int *)argument : (int)argument;
}

static int qt_message_box(const char *name, void *parent, const void *title,
                          const void *message, uintptr_t buttons, int default_button, int icon)
{
    QtSymbol symbol = {name, NULL, 0};
    resolve_qt(&symbol);
    bool (*adapter)(void *, const void *, const void *, int, int, int, int *) =
        helper(symbol.major, "porthole_qt_ui_message_box");
    int result;
    if (!qt_ui_stock_depth && adapter && adapter(parent, title, message, qt_ui_flags(symbol.major, buttons), default_button, icon, &result))
        return result;
    if (!symbol.original)
        return 0;
    ++qt_ui_stock_depth;
    result = ((int (*)(void *, const void *, const void *, uintptr_t, int))symbol.original)(
        parent, title, message, buttons, default_button);
    --qt_ui_stock_depth;
    return result;
}

#define QT_MESSAGE_BOX(wrapper, method, icon) \
    int wrapper(void *, const void *, const void *, uintptr_t, int) \
        __asm__("_ZN11QMessageBox" method "EP7QWidgetRK7QStringS4_6QFlagsINS_14StandardButtonEES6_"); \
    int wrapper(void *parent, const void *title, const void *message, uintptr_t buttons, int default_button) \
    { \
        return qt_message_box("_ZN11QMessageBox" method "EP7QWidgetRK7QStringS4_6QFlagsINS_14StandardButtonEES6_", \
                              parent, title, message, buttons, default_button, icon); \
    }

QT_MESSAGE_BOX(qt_message_information, "11information", 1)
QT_MESSAGE_BOX(qt_message_question, "8question", 4)
QT_MESSAGE_BOX(qt_message_warning, "7warning", 2)
QT_MESSAGE_BOX(qt_message_critical, "8critical", 3)
#undef QT_MESSAGE_BOX

int qt_input_int(void *, const void *, const void *, int, int, int, int, bool *, uintptr_t)
    __asm__("_ZN12QInputDialog6getIntEP7QWidgetRK7QStringS4_iiiiPb6QFlagsIN2Qt10WindowTypeEE");

int qt_input_int(void *parent, const void *title, const void *label, int value,
                 int minimum, int maximum, int step, bool *ok, uintptr_t flags)
{
    QtSymbol symbol = {"_ZN12QInputDialog6getIntEP7QWidgetRK7QStringS4_iiiiPb6QFlagsIN2Qt10WindowTypeEE", NULL, 0};
    resolve_qt(&symbol);
    bool (*adapter)(void *, const void *, const void *, int, int, int, int, bool *, int, int *) =
        helper(symbol.major, "porthole_qt_ui_input_int");
    int result;
    if (!qt_ui_stock_depth && adapter && adapter(parent, title, label, value, minimum, maximum, step, ok, qt_ui_flags(symbol.major, flags), &result))
        return result;
    if (!symbol.original)
        return value;
    ++qt_ui_stock_depth;
    result = ((int (*)(void *, const void *, const void *, int, int, int, int, bool *, uintptr_t))symbol.original)(
        parent, title, label, value, minimum, maximum, step, ok, flags);
    --qt_ui_stock_depth;
    return result;
}

/* QString is returned in caller-owned storage in the Linux x86_64 C++ ABI.
 * The versioned helper constructs the real QString there on success. */
static void *qt_input_text_call(const char *name, bool has_hints, void *result, void *parent,
                                const void *title, const void *label, int echo, const void *text,
                                bool *ok, uintptr_t flags, uintptr_t hints)
{
    QtSymbol symbol = {name, NULL, 0};
    resolve_qt(&symbol);
    bool (*adapter)(void *, void *, const void *, const void *, int, const void *, bool *, int, int) =
        helper(symbol.major, "porthole_qt_ui_input_text");
    if (!qt_ui_stock_depth && adapter && adapter(result, parent, title, label, echo, text, ok,
                                                qt_ui_flags(symbol.major, flags), has_hints ? qt_ui_flags(symbol.major, hints) : 0))
        return result;
    if (!symbol.original)
        return result;
    ++qt_ui_stock_depth;
    if (has_hints)
        ((void *(*)(void *, void *, const void *, const void *, int, const void *, bool *, uintptr_t, uintptr_t))symbol.original)(
            result, parent, title, label, echo, text, ok, flags, hints);
    else
        ((void *(*)(void *, void *, const void *, const void *, int, const void *, bool *, uintptr_t))symbol.original)(
            result, parent, title, label, echo, text, ok, flags);
    --qt_ui_stock_depth;
    return result;
}

#define QT_INPUT_TEXT_SYMBOL "_ZN12QInputDialog7getTextEP7QWidgetRK7QStringS4_N9QLineEdit8EchoModeES4_Pb6QFlagsIN2Qt10WindowTypeEE"
#define QT_INPUT_TEXT_HINTS "S8_INS9_15InputMethodHintEE"
void *qt_input_text(void *, void *, const void *, const void *, int, const void *, bool *, uintptr_t, uintptr_t)
    __asm__(QT_INPUT_TEXT_SYMBOL QT_INPUT_TEXT_HINTS);
void *qt_input_text(void *result, void *parent, const void *title, const void *label,
                    int echo, const void *text, bool *ok, uintptr_t flags, uintptr_t hints)
{
    return qt_input_text_call(QT_INPUT_TEXT_SYMBOL QT_INPUT_TEXT_HINTS, true, result,
                              parent, title, label, echo, text, ok, flags, hints);
}

void *qt4_input_text(void *, void *, const void *, const void *, int, const void *, bool *, uintptr_t)
    __asm__(QT_INPUT_TEXT_SYMBOL);
void *qt4_input_text(void *result, void *parent, const void *title, const void *label,
                     int echo, const void *text, bool *ok, uintptr_t flags)
{
    return qt_input_text_call(QT_INPUT_TEXT_SYMBOL, false, result, parent, title, label, echo, text, ok, flags, 0);
}
#undef QT_INPUT_TEXT_SYMBOL
#undef QT_INPUT_TEXT_HINTS

static void *qt_input_item_call(const char *name, bool has_hints, void *result, void *parent,
                                const void *title, const void *label, const void *choices, int index,
                                bool editable, bool *ok, uintptr_t flags, uintptr_t hints)
{
    QtSymbol symbol = {name, NULL, 0};
    resolve_qt(&symbol);
    bool (*adapter)(void *, void *, const void *, const void *, const void *, int, bool, bool *, int, int) =
        helper(symbol.major, "porthole_qt_ui_input_item");
    if (!qt_ui_stock_depth && adapter && adapter(result, parent, title, label, choices, index, editable, ok,
                                                qt_ui_flags(symbol.major, flags), has_hints ? qt_ui_flags(symbol.major, hints) : 0))
        return result;
    if (!symbol.original)
        return result;
    ++qt_ui_stock_depth;
    if (has_hints)
        ((void *(*)(void *, void *, const void *, const void *, const void *, int, bool, bool *, uintptr_t, uintptr_t))symbol.original)(
            result, parent, title, label, choices, index, editable, ok, flags, hints);
    else
        ((void *(*)(void *, void *, const void *, const void *, const void *, int, bool, bool *, uintptr_t))symbol.original)(
            result, parent, title, label, choices, index, editable, ok, flags);
    --qt_ui_stock_depth;
    return result;
}

#define QT_INPUT_ITEM_SYMBOL(items) "_ZN12QInputDialog7getItemEP7QWidgetRK7QStringS4_" items "ibPb6QFlagsIN2Qt10WindowTypeEE"
#define QT_INPUT_ITEM(wrapper, symbol) \
    void *wrapper(void *, void *, const void *, const void *, const void *, int, bool, bool *, uintptr_t, uintptr_t) \
        __asm__(symbol); \
    void *wrapper(void *result, void *parent, const void *title, const void *label, const void *items, \
                  int index, bool editable, bool *ok, uintptr_t flags, uintptr_t hints) \
    { \
        return qt_input_item_call(symbol, true, result, parent, title, label, items, index, editable, ok, flags, hints); \
    }

QT_INPUT_ITEM(qt_input_item, QT_INPUT_ITEM_SYMBOL("RK11QStringList") "S9_INSA_15InputMethodHintEE")
QT_INPUT_ITEM(qt6_input_item, QT_INPUT_ITEM_SYMBOL("RK5QListIS2_E") "SA_INSB_15InputMethodHintEE")
#undef QT_INPUT_ITEM

void *qt4_input_item(void *, void *, const void *, const void *, const void *, int, bool, bool *, uintptr_t)
    __asm__(QT_INPUT_ITEM_SYMBOL("RK11QStringList"));
void *qt4_input_item(void *result, void *parent, const void *title, const void *label,
                     const void *items, int index, bool editable, bool *ok, uintptr_t flags)
{
    return qt_input_item_call(QT_INPUT_ITEM_SYMBOL("RK11QStringList"), false, result, parent,
                              title, label, items, index, editable, ok, flags, 0);
}
#undef QT_INPUT_ITEM_SYMBOL
