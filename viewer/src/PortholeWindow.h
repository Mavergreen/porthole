#import <Cocoa/Cocoa.h>
#import "remote_display.h"
#import "PortholeAccessibilityMirror.h"

BOOL PortholeIsGuestWindow(NSWindow *window);

@interface PortholeWindow : NSObject
@property(readonly,nonatomic) NSWindow *nativeWindow;
// The window's X window id, which names its accessibility object on the Linux side (0 = unknown).
@property(readonly,nonatomic) long xid;
// frame.origin = the window's server-side (root) position; frame.size = its size.
// override-redirect windows (menus/popovers) are shown borderless, never take key
// focus, and are positioned at their server position relative to `parentTopLeft`.
- (instancetype)initWithSession:(rds_session *)session wid:(NSInteger)wid frame:(NSRect)frame
               overrideRedirect:(BOOL)overrideRedirect parentTopLeft:(NSPoint)parentTopLeft
                          title:(NSString *)title xid:(long)xid;
- (void)drawRGB:(NSData *)rgb rect:(NSRect)rect coding:(NSString *)coding rowstride:(NSInteger)stride;
// Set the remote app's pointer shape over this window (nil = platform default).
- (void)setAppCursor:(NSCursor *)cursor;
// Center this window on the main screen. Used for the tray/hotkey-summoned Quick
// Access panel, which modern 1Password shows as a centered floating window.
- (void)centerOnScreen;
// Bring this window back on screen and focus it (e.g. re-launching the app while
// it sits resident in the menu bar with its window closed).
- (void)showFront;
// A user's close of this window also closes it in the app (dialogs; not the main window or popups).
@property(assign, nonatomic) BOOL closeTellsApp;
// Show this popup as the key window (used for the Quick Access panel, so it captures
// the keyboard without the main window needing to be shown/focused).
- (void)makeKeyPopup;
// Inject a synthetic Ctrl(+Shift)+<key> shortcut into the session (menu-driven
// actions: Lock = Ctrl+Shift+L, Settings = Ctrl+comma). keyname is the X keysym
// name, keyval its Latin-1 codepoint (0 for named keys).
- (void)sendControlShortcut:(NSString *)keyname keyval:(uint32_t)keyval shift:(BOOL)shift;
// General combo forwarder for menu-manifest items: hold `mods` (X modifier names:
// "control"/"shift"/"mod1") and press `keyname` (X keysym name; keyval its codepoint).
- (void)sendCombo:(NSArray *)mods keyname:(NSString *)keyname keyval:(uint32_t)keyval;
// Is this the app's key (focused) window? Lets the main-menu Edit actions route a
// forwarded shortcut to whichever viewer window currently has focus.
- (BOOL)isKeyWindow;
// Is this window on screen?
- (BOOL)isOnScreen;
// The app removed this window: take it off the screen now. Freeing it can wait for an
// autorelease pool that AppKit drains only after the next input event.
- (void)remove;
// The app resized this window itself (a prompt growing to fit its wrapped text): take that size,
// keeping the top edge where it is. Ignored while the user is resizing it.
- (void)appResizedTo:(NSSize)size;
// The viewer's copy of the app's accessibility tree, which answers Mac accessibility questions
// about this window's contents (not retained; nil = nobody, and the window is an empty group).
// Given one, the window asks the app which of its windows it is, and warms its copy.
@property(assign, nonatomic) PortholeAccessibilityMirror *accessibilityMirror;
// The mirror's `changed` report, if it is about this window's contents: the Mac is told. With
// `claim`, a focus report names an element here even when no window is known to hold it.
- (BOOL)accessibilityChanged:(NSString *)ref what:(NSString *)what claim:(BOOL)claim;
// The app delegate's share of the mirror's `changed` reports: each of `windows` is told, and a focus
// none of them holds goes to `fallback` (the key window, else the main one), which claims it.
+ (void)accessibilityChanged:(NSString *)ref what:(NSString *)what inWindows:(NSArray *)windows
                    fallback:(PortholeWindow *)fallback;
// What had focus when the viewer connected (the `focus` reply), as a focus event for the mirror;
// nil when the reply names nothing, or an event has said since.
+ (NSDictionary *)accessibilityFocusEventFromReply:(NSDictionary *)reply mirror:(PortholeAccessibilityMirror *)mirror;
// Has this window made an element for this ref?
- (BOOL)knowsAccessibilityRef:(NSString *)ref;
// Top-left screen coordinate (y measured from the top) of this window's content
// view -- used to place child popups at the right spot.
- (NSPoint)contentTopLeftScreen;
@end
