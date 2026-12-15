// PortholeWindowTitles -- what a remote window's title says. An app's manifest may name states its
// titles show, top-level "states": {"locked": {"titlePrefix": "Lock Screen"}} (1Password names its
// locked window "Lock Screen — 1Password"); menu items can then be enabled only in or out of one.
#import <Foundation/Foundation.h>
NSString *PortholeTitleFromMetadata(id metadata);
long PortholeXidFromMetadata(id metadata);   // the window's X id (xpra sends hex text); 0 = unknown
// YES when any title shows `state` as `states` (the manifest's "states") defines it.
BOOL PortholeTitlesSayState(NSArray *titles, NSDictionary *states, NSString *state);
NSString *PortholeTrackedTitle(BOOL overrideRedirect, NSString *title);   // nil: not a window we track
// A menu item's "enabledWhen": "<state>", "not:<state>", or "unlocked" (as "not:locked"); none or an
// unknown condition leaves it enabled.
BOOL PortholeEnabledWhen(NSString *condition, NSArray *titles, NSDictionary *states);
BOOL PortholeWantsDockIcon(BOOL visibleAppWindow, NSUInteger trayCount, BOOL unread);  // no tray to click -> keep the Dock
BOOL PortholeCloseTellsApp(BOOL isMainWindow, BOOL overrideRedirect);       // a Mac close closes it in the app
BOOL PortholeQuitsWhenWindowsClose(BOOL appHasShownSomething, NSUInteger trayCount);  // not while still starting
// What the viewer does when the app maps a window. A Mac app comes forward when the user launches
// it and stays put when launched at login. A new window of its own later (a prompt) takes focus even
// from the background: left behind another app's focused window, a password typed by reflex would
// land there. Popups of an app in the background stay put.
typedef enum { PortholeWindowActivate, PortholeWindowStay } PortholeNewWindowAction;
PortholeNewWindowAction PortholeNewWindowFor(BOOL overrideRedirect, BOOL appShownSomething, BOOL appActive,
                                             BOOL launchedAtLogin, BOOL userAsked);
// The app resized its own window: from xpra's window-move-resize [TYPE, wid, x, y, w, h, ...],
// window-resized [TYPE, wid, w, h, ...] or configure-override-redirect [TYPE, wid, x, y, w, h], the
// window and the size it now has. TYPE is the packet's type, decoded. NO for anything else, or a
// packet without a usable size.
BOOL PortholeAppResize(NSString *type, NSArray *packet, long *wid, int *w, int *h);
