#define _GNU_SOURCE
#include <dlfcn.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

/* Qt 5 returns QColor through caller-owned storage. Scope this wrapper to
 * Qt_6 so its two-register return ABI cannot intercept a Qt 5 client. */
typedef struct { uint64_t words[2]; } Qt6ColorReturn;

#define QT6_GET_COLOR "_ZN12QColorDialog8getColorERK6QColorP7QWidgetRK7QString6QFlagsINS_17ColorDialogOptionEE"
__asm__(".symver qt6_get_color," QT6_GET_COLOR "@Qt_6,remove");

Qt6ColorReturn qt6_get_color(const void *initial, void *parent, const void *title, int options)
{
    Qt6ColorReturn result = {{0, 0}};
    const char *enabled = getenv("PORTHOLE_NATIVE_UI_COLOR");
    if (enabled && strcmp(enabled, "1") == 0) {
        void *(*resolve)(void) = dlsym(RTLD_DEFAULT, "porthole_qt_color_adapter");
        if (resolve) {
            bool (*adapter)(void *, const void *, void *, const void *, int) = resolve();
            if (adapter && adapter(&result, initial, parent, title, options))
                return result;
        }
    }
    Qt6ColorReturn (*original)(const void *, void *, const void *, int) = dlvsym(RTLD_NEXT, QT6_GET_COLOR, "Qt_6");
    return original ? original(initial, parent, title, options) : result;
}
#undef QT6_GET_COLOR
