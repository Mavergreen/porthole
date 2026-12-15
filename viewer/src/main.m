#import <Cocoa/Cocoa.h>
#include <signal.h>
#import <Carbon/Carbon.h>   // RegisterEventHotKey (an app's declared global hotkeys)
#import "PortholeGlobalHotkeys.h"
#import "PortholeHotkeyRun.h"
#import "PortholeTrayMenuSpec.h"
#import "remote_display.h"
#import "PortholeWindow.h"
#import "PortholeAccessibilityClient.h"
#import "PortholeAccessibilityElement.h"
#import "PortholeAccessibilityMirror.h"
#import "PortholeKeyboard.h"
#import "PortholeAudioPlayer.h"
#import "PortholeDeviceInventory.h"
#import "PortholeDeviceSession.h"
#import <sys/stat.h>
#import "PortholeMenuController.h"
#import "PortholeStaticMenuProducer.h"
#import "PortholeRemoteMenuProducer.h"
#import "PortholeMenuModel.h"
#import "PortholeTrayArt.h"
#import "PortholeMenubarArt.h"
#import "PortholeWindowTitles.h"
#import "PortholeURLQueue.h"
#import "PortholeLaunchArgs.h"
#import "PortholeLaunchSession.h"
#import "PortholeLaunchWindow.h"
#import "PortholeLaunchFeedback.h"
#import "PortholeUpdateItem.h"
#import "PortholeHostScreenState.h"
#import "PortholeNotifications.h"
#import "PortholeReplyRecovery.h"
#import "PortholeBadgeMonitor.h"
#import "PortholeFileDialogs.h"
#import "PortholeNativeUIPresenter.h"
#import "PortholePrintSetup.h"
#import "PortholeFontDirectory.h"
#import "PortholeNativeUIRequest.h"
#import "PortholeFileDialogRequest.h"
#import "PortholeFileDialogPanel.h"

static NSString *PortholeAppSlug(void) {
    NSString *last = [[[[NSBundle mainBundle] bundleIdentifier] componentsSeparatedByString:@"."] lastObject];
    return last.length ? last : @"app";
}
static PortholeHostScreenState *PortholeStartHostScreenState(PortholeLaunchArgs *args, NSString *command, NSString *slug) {
    if (args.prepare) return nil;
    PortholeHostScreenState *state = [[[PortholeHostScreenState alloc] initWithCommand:command slug:slug] autorelease];
    [state start];
    return state;
}

static void PortholeActivateAppWithMenu(NSApplication *app, NSRunningApplication *process) {
    // An accessory can become active and show a window, but it cannot own the menu bar.
    BOOL promoted = [app activationPolicy] != NSApplicationActivationPolicyRegular;
    if (promoted) [app setActivationPolicy:NSApplicationActivationPolicyRegular];
    if ((promoted || ![app isActive] || ![process isActive]) &&
        ![process activateWithOptions:NSApplicationActivateIgnoringOtherApps])
        [app activateIgnoringOtherApps:YES];
}

// The native (Cocoa) shell. It drives a remote-display session through the
// remote_display C interface and renders/handles input via NSWindow/NSEvent/
// NSPasteboard. It knows nothing about Xpra beyond asking for that backend.
@interface PortholeAppDelegate : NSObject <NSApplicationDelegate, NSMenuDelegate, PortholeMenuStaticInvoker,
                                           PortholeLaunchSessionDelegate, PortholeLaunchFeedbackSink, PortholeNotificationsDelegate, PortholeBadgeMonitorDelegate, PortholeReplyRecoveryDelegate, PortholeNotificationNavigationDelegate, PortholeFileDialogsDelegate>
- (void)activateForAppWindow;
- (void)newWindowWid:(long)wid frame:(NSRect)frame overrideRedirect:(BOOL)overrideRedirect title:(NSString *)title menuPopupParent:(long)parent xid:(long)xid;
- (void)windowWid:(long)wid retitled:(NSString *)title;
- (void)windowWid:(long)wid resizedTo:(NSSize)size;
- (void)raiseWindowWid:(long)wid;
- (void)drawWid:(long)wid rect:(NSRect)rect encoding:(NSString *)enc
         pixels:(const void *)pixels length:(size_t)len rowstride:(int)rowstride;
- (void)lostWid:(long)wid;
- (void)clipboardSetText:(NSData *)utf8;
- (void)clipboardWantsText;
- (void)openURL:(NSString *)urlString;
- (void)revealLinuxPaths:(NSArray *)paths folders:(BOOL)folders;
- (void)notifyID:(uint32_t)nid replaces:(uint32_t)replaces summary:(NSString *)summary body:(NSString *)body defaultAction:(BOOL)hasDefault replyToken:(NSString *)token navigationTarget:(NSString *)target;
- (void)closeNotificationID:(uint32_t)nid;
- (PortholeNotifications *)notificationBridge;
- (PortholeNotificationNavigation *)navigationBridge;
- (NSArray *)restartCommand;
- (PortholeFileDialogs *)fileDialogs;
- (void)nativeUIRequest:(const char *)request;
- (BOOL)submitPreparedPrint:(NSString *)token pdf:(NSData *)pdf;
- (void)cancelNativeUIRequest:(NSString *)token;
- (void)openFileNamed:(NSString *)filename mimetype:(NSString *)mimetype data:(NSData *)data;
- (void)printFileNamed:(NSString *)filename mimetype:(NSString *)mimetype data:(NSData *)data;
- (void)setCursorWidth:(int)w height:(int)h xhot:(int)xhot yhot:(int)yhot bgra:(NSData *)bgra;
- (void)resetCursor;
- (void)newTrayWid:(long)wid w:(int)w h:(int)h;
- (NSImage *)imageFromCoding:(NSString *)coding pixels:(NSData *)pixels w:(int)w h:(int)h stride:(int)stride;
- (void)globalHotkeyPressed:(UInt32)index;
- (void)sessionDisconnected;
- (instancetype)initWithHeldLaunch:(PortholeLaunchSession *)launch held:(NSTimeInterval)held
                   hostScreenState:(PortholeHostScreenState *)hostScreenState;
@end

@implementation PortholeAppDelegate {
    rds_session *_session;
    PortholeNotifications *_notifications;
    PortholeNotificationNavigation *_notificationNavigation;
    PortholeFileDialogs *_fileDialogs;
    PortholeNativeUIPresenter *_nativeUI;
    PortholePrintSetup *_printSetup;
    PortholeBadgeMonitor *_badgeMonitor;
    NSNumber *_badgeCount;
    NSMutableDictionary *_windows;
    NSMutableSet *_hiddenMenuPopups;
    NSMutableDictionary *_trays;   // wid -> NSStatusItem (forwarded system-tray icons)
    NSMutableDictionary *_trayArt; // wid -> its last frame, to redraw when the menu bar's appearance changes
    PortholeMenubarArt *_menubarArt; // the app's own Mac pictures for its tray art, if it has them
    NSDate *_menubarArtDate;         // ...as of its cache's modification date
    NSMutableDictionary *_titles;  // wid -> current title of each normal window
    BOOL _trayPopupPending;        // Quick Access summoned -> center the next OR popup
    NSInteger _mainWid;        // first normal window; popups position relative to it
    NSInteger _pbChangeCount;  // last-seen local pasteboard changeCount (loop guard)
    NSTimer *_pbTimer;         // polls the local clipboard for user copies
    NSArray *_trayItems;           // PortholeTrayMenuItem*, the menu-bar menu's declared items
    NSArray *_globalHotkeys;       // PortholeGlobalHotkey*, the app's manifest's; index+1 is its Carbon id
    EventHotKeyRef *_globalHotkeyRefs;
    NSTimer *_outputRouteTimer;
    PortholeDeviceBridge *_deviceBridge;
    PortholeDeviceBridge *_cameraBridge;
    NSString *_deviceSocketDirectory;
    BOOL _deviceBridgeSleeping;
    PortholeAudioPlayer *_audio;     // plays the app's forwarded audio out the speakers
    PortholeMenuController *_menuController;
    PortholeStaticMenuProducer *_staticMenu;   // retained
    PortholeRemoteMenuProducer *_remoteMenu;   // retained
    NSString *_lostMarker;         // written just before we exit on a lost backend
    PortholeLaunchSession *_launch;       // the launcher we run with --launch, until it says ready
    PortholeLaunchWindow *_launchWindow;  // its progress window, made on first need
    BOOL _preparing;                      // --prepare: show setup, then quit; never connect
    PortholeLaunchFeedback *_feedback;    // when the launch window shows
    NSTimeInterval _held;                 // how long main() held the launch before AppKit started
    BOOL _openAfterPrepare;               // opened while preparing: open the app once the build is done
    NSString *_runningImage;              // the image the app's container runs, from the launcher
    BOOL _appShownSomething;              // the app has put up a window or tray of its own
    PortholeURLQueue *_urls;              // links to the app, held until it is up
    BOOL _launchedAtLogin;                // a Login Item launch: stay put until the user activates it
    PortholeHostScreenState *_hostScreenState;
    NSMutableSet *_replyRecoveryWindows;
    BOOL _sessionEnded;
    PortholeAccessibilityClient *_accessibility;   // answers for the app's windows, once its socket is up
    PortholeAccessibilityMirror *_accessibilityCopy;   // its tree, which the windows answer from
}

- (instancetype)initWithHeldLaunch:(PortholeLaunchSession *)launch held:(NSTimeInterval)held
                   hostScreenState:(PortholeHostScreenState *)hostScreenState {
    if ((self = [super init])) { _launch = [launch retain]; _held = held; _hostScreenState = [hostScreenState retain]; }
    return self;
}

// ---- session event callbacks (backend -> shell), bridged from C ----
static void cb_new_window(void *ctx, long wid, int x, int y, int w, int h, int overrideRedirect, const char *title, long menuPopupParent, long xid) {
    NSString *t = title ? [NSString stringWithUTF8String:title] : nil;
    [(PortholeAppDelegate *)ctx newWindowWid:wid frame:NSMakeRect(x, y, w, h)
                     overrideRedirect:overrideRedirect ? YES : NO title:t menuPopupParent:menuPopupParent xid:xid];
}
static void cb_draw(void *ctx, long wid, int x, int y, int w, int h,
                    const char *encoding, const void *pixels, size_t len, int rowstride) {
    [(PortholeAppDelegate *)ctx drawWid:wid rect:NSMakeRect(x, y, w, h)
                         encoding:[NSString stringWithUTF8String:encoding]
                           pixels:pixels length:len rowstride:rowstride];
}
static void cb_lost_window(void *ctx, long wid) { [(PortholeAppDelegate *)ctx lostWid:wid]; }
static void cb_clipboard_set_text(void *ctx, const char *utf8, size_t len) {
    [(PortholeAppDelegate *)ctx clipboardSetText:[NSData dataWithBytes:utf8 length:len]];
}
static void cb_clipboard_wants_text(void *ctx) { [(PortholeAppDelegate *)ctx clipboardWantsText]; }
static void cb_file_reveal(void *ctx, int folders, const char * const *paths, size_t count) {
    NSMutableArray *linuxPaths = [NSMutableArray arrayWithCapacity:count];
    for (size_t i = 0; i < count; i++) {
        NSString *path = [NSString stringWithUTF8String:paths[i]];
        if (!path) return;
        [linuxPaths addObject:path];
    }
    [(PortholeAppDelegate *)ctx revealLinuxPaths:linuxPaths folders:folders];
}

static void cb_open_url(void *ctx, const char *url) {
    if (url) [(PortholeAppDelegate *)ctx openURL:[NSString stringWithUTF8String:url]];
}
static void cb_notify(void *ctx, uint32_t nid, uint32_t replaces, int hasDefault, const char *summary, const char *body, const char *token, const char *target) {
    [(PortholeAppDelegate *)ctx notifyID:nid replaces:replaces
                               summary:(summary ? [NSString stringWithUTF8String:summary] : @"")
                                  body:(body ? [NSString stringWithUTF8String:body] : @"") defaultAction:hasDefault
                            replyToken:token ? [NSString stringWithUTF8String:token] : nil
                      navigationTarget:target ? [NSString stringWithUTF8String:target] : nil];
}
static void cb_notify_rich(void *ctx, uint32_t nid, uint32_t replaces, int hasDefault, const char *summary, const char *body, const char *token, const char *target, const char *json, const void *png, size_t length) {
    NSData *data=json ? [[NSString stringWithUTF8String:json] dataUsingEncoding:NSUTF8StringEncoding] : nil;
    NSArray *actions=data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
    [[(PortholeAppDelegate *)ctx notificationBridge] showID:nid replaces:replaces
        summary:summary ? [NSString stringWithUTF8String:summary] : @"" body:body ? [NSString stringWithUTF8String:body] : @""
        defaultAction:hasDefault replyToken:token ? [NSString stringWithUTF8String:token] : nil
        navigationTarget:target ? [NSString stringWithUTF8String:target] : nil actions:actions
        imageData:png && length ? [NSData dataWithBytes:png length:length] : nil];
}
static void cb_notify_reply_result(void *ctx, uint32_t nid, const char *token, const char *status) {
    [[(PortholeAppDelegate *)ctx notificationBridge] replyResultID:nid
        token:token ? [NSString stringWithUTF8String:token] : nil
        status:status ? [NSString stringWithUTF8String:status] : nil];
}
static void cb_notification_navigation_available(void *ctx, int available) {
    [[(PortholeAppDelegate *)ctx navigationBridge] serverAvailable:available];
}
static void cb_notification_navigation_result(void *ctx, const char *request, const char *status) {
    [[(PortholeAppDelegate *)ctx navigationBridge]
        resultRequest:request ? [NSString stringWithUTF8String:request] : nil
               status:status ? [NSString stringWithUTF8String:status] : nil];
}
static void cb_native_ui(void *ctx, const char *request) {
    [(PortholeAppDelegate *)ctx nativeUIRequest:request];
}
static int cb_prepared_print(void *ctx, const char *token, const void *pdf, size_t length) {
    if (!token || !pdf || !length || length > 8 * 1024 * 1024) return 0;
    return [(PortholeAppDelegate *)ctx submitPreparedPrint:[NSString stringWithUTF8String:token]
                                                    pdf:[NSData dataWithBytes:pdf length:length]];
}
static void cb_native_ui_cancel(void *ctx, const char *token) {
    [(PortholeAppDelegate *)ctx cancelNativeUIRequest:[NSString stringWithUTF8String:token]];
}
static void cb_file_dialog(void *ctx, const char *json) {
    NSData *data=[[NSString stringWithUTF8String:json] dataUsingEncoding:NSUTF8StringEncoding];
    NSDictionary *request=[NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
    [[(PortholeAppDelegate *)ctx fileDialogs] enqueue:request];
}
static void cb_file_dialog_cancel(void *ctx, const char *token) {
    [[(PortholeAppDelegate *)ctx fileDialogs] cancel:[NSString stringWithUTF8String:token]];
}
static void cb_notify_close(void *ctx, uint32_t nid) {
    [(PortholeAppDelegate *)ctx closeNotificationID:nid];
}
static void cb_open_file(void *ctx, const char *filename, const char *mimetype,
                         const void *data, size_t len) {
    [(PortholeAppDelegate *)ctx openFileNamed:(filename ? [NSString stringWithUTF8String:filename] : @"download")
                              mimetype:(mimetype ? [NSString stringWithUTF8String:mimetype] : @"")
                                  data:[NSData dataWithBytes:data length:len]];
}
static void cb_print_file(void *ctx, const char *filename, const char *mimetype,
                          const void *data, size_t len) {
    [(PortholeAppDelegate *)ctx printFileNamed:(filename ? [NSString stringWithUTF8String:filename] : @"document")
                               mimetype:(mimetype ? [NSString stringWithUTF8String:mimetype] : @"")
                                   data:[NSData dataWithBytes:data length:len]];
}
static void cb_set_cursor(void *ctx, int w, int h, int xhot, int yhot, const void *bgra, size_t len) {
    [(PortholeAppDelegate *)ctx setCursorWidth:w height:h xhot:xhot yhot:yhot
                                    bgra:[NSData dataWithBytes:bgra length:len]];
}
static void cb_reset_cursor(void *ctx) { [(PortholeAppDelegate *)ctx resetCursor]; }
static void cb_new_tray(void *ctx, long wid, int w, int h) { [(PortholeAppDelegate *)ctx newTrayWid:wid w:w h:h]; }
static void cb_window_resized(void *ctx, long wid, int w, int h) {
    [(PortholeAppDelegate *)ctx windowWid:wid resizedTo:NSMakeSize(w, h)];
}
static void cb_window_raise(void *ctx, long wid) {
    [(PortholeAppDelegate *)ctx raiseWindowWid:wid];
}
static void cb_window_title(void *ctx, long wid, const char *title) {
    [(PortholeAppDelegate *)ctx windowWid:wid retitled:(title ? [NSString stringWithUTF8String:title] : nil)];
}
static void cb_audio_out(void *ctx, const char *codec, const void *data, size_t len) {
    (void)codec;   // we only advertise mp3
    [(PortholeAppDelegate *)ctx audioOut:(len ? [NSData dataWithBytes:data length:len] : nil)];
}
static void cb_disconnected(void *ctx) { [(PortholeAppDelegate *)ctx sessionDisconnected]; }

// Carbon global-hotkey handler: hands the pressed hotkey (its id is its index + 1) to the delegate.
static OSStatus porthole_hotkey_handler(EventHandlerCallRef next, EventRef event, void *userData) {
    (void)next;
    EventHotKeyID hkID = {0, 0};
    GetEventParameter(event, kEventParamDirectObject, typeEventHotKeyID, NULL, sizeof(hkID), NULL, &hkID);
    if (hkID.signature == 'PHGK' && hkID.id > 0) [(PortholeAppDelegate *)userData globalHotkeyPressed:hkID.id - 1];
    return noErr;
}

- (void)applicationWillFinishLaunching:(NSNotification *)n {
    // Links to the app (its URL_SCHEMES, in Info.plist): the launcher hands each to the app.
    _urls = [[PortholeURLQueue alloc] init];
    [[NSAppleEventManager sharedAppleEventManager] setEventHandler:self
        andSelector:@selector(getURL:withReplyEvent:) forEventClass:kInternetEventClass andEventID:kAEGetURL];
}
- (void)applicationDidBecomeActive:(NSNotification *)n { _launchedAtLogin = NO; }
- (void)activateForAppWindow {
    _launchedAtLogin = NO;
    PortholeActivateAppWithMenu(NSApp, [NSRunningApplication currentApplication]);
}
- (void)getURL:(NSAppleEventDescriptor *)e withReplyEvent:(NSAppleEventDescriptor *)reply {
    NSString *url = [[e paramDescriptorForKeyword:keyDirectObject] stringValue];
    if (url.length) [self openURLs:[_urls add:url]];
}
- (void)openURLs:(NSArray *)urls {
    NSString *launcher = [[[NSBundle mainBundle] resourcePath]
                          stringByAppendingPathComponent:[@"bin" stringByAppendingPathComponent:[self appSlug]]];
    for (NSString *u in urls) PortholeRunDetached(@[launcher, @"--open-url", u]);
}
// The app has put up a window or tray of its own: it is up, so held links can go.
- (void)appIsUp {
    if (_appShownSomething) return;
    [_hostScreenState sessionReady];
    _appShownSomething = YES;
    [self openURLs:[_urls appIsUp]];
}

- (void)applicationDidFinishLaunching:(NSNotification *)n {
    PortholeLaunchArgs *la = PortholeParseLaunchArgs([[NSProcessInfo processInfo] arguments]);
    _preparing = la.prepare;
    // A Login Item launch doesn't come forward on its own (PortholeNewWindowFor).
    _launchedAtLogin = PortholeLaunchedAsLoginItem([[NSAppleEventManager sharedAppleEventManager] currentAppleEvent]);
    _windows = [[NSMutableDictionary alloc] init];
    _trays = [[NSMutableDictionary alloc] init];
    _trayArt = [[NSMutableDictionary alloc] init];
    [[NSDistributedNotificationCenter defaultCenter] addObserver:self
        selector:@selector(menuBarAppearanceChanged:) name:@"AppleInterfaceThemeChangedNotification" object:nil];
    _titles = [[NSMutableDictionary alloc] init];
    PortholeNotifications *bridge = [self notificationBridge];
    if (la.navigationTarget) [self notifications:bridge resumeTarget:la.navigationTarget request:la.navigationRequest];
    id launchNote = n.userInfo[NSApplicationLaunchUserNotificationKey];
    if ([launchNote isKindOfClass:[NSUserNotification class]]) [bridge handleLaunchNotification:launchNote];
    [NSApp setMainMenu:[self buildMainMenu]];   // real App/Edit/Window menus
    [self setUpMenuBridge];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(editWindowChanged:)
        name:NSWindowDidBecomeKeyNotification object:nil];
    // Started with --launch: run the app's launcher until it says which socket to connect. Its window
    // shows for real work, a question or an error; a routine launch shows nothing (main() held it while the Dock bounced).
    // Otherwise connect straight away: a socket path argument > PORTHOLE_SOCKET > a temp default.
    if (la.launcherPath) {
        // main() already ran and held a routine launch (the Dock bounced meanwhile); a prepare starts here.
        if (!_launch) _launch = [[PortholeLaunchSession alloc] initWithLauncher:la.launcherPath arguments:la.launcherArgs];
        _launch.delegate = self;
        _preparing = la.prepare;
        _feedback = [[PortholeLaunchFeedback alloc] initWithSink:self preparing:_preparing];
        // Feedback first: -start delivers what the hold read (ready, a question, an error) at once.
        [_feedback startAfterHold:_held];   // an install's prepare is why the window exists, so it shows at once
        [_launch start];
        return;
    }
    NSString *socketPath = la.socketPath;
    NSDictionary *env = [[NSProcessInfo processInfo] environment];
    if (!socketPath.length && [env[@"PORTHOLE_SOCKET"] length]) socketPath = env[@"PORTHOLE_SOCKET"];
    if (!socketPath.length)
        socketPath = [NSTemporaryDirectory() stringByAppendingPathComponent:@"porthole-xpra.sock"];
    [self wearIcon:env[@"PORTHOLE_APP_ICON"]];   // a launcher run by hand still hands it over this way
    [self connectToSocket:socketPath];
}

- (NSString *)appName {
    return [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleName"] ?: [[NSProcessInfo processInfo] processName];
}

- (PortholeLaunchWindow *)launchWindow {
    if (!_launchWindow)
        _launchWindow = [[PortholeLaunchWindow alloc] initWithTitle:[self appName]
                                                               icon:[NSApp applicationIconImage]];
    return _launchWindow;
}

// PortholeLaunchFeedbackSink: what the launch shows, as the feedback policy decides.
- (void)feedbackShowWindow {
    [[self launchWindow] show];
    [self activateForAppWindow];
}
- (void)feedbackCloseWindow { [_launchWindow close]; }
- (void)feedbackSchedule:(PortholeFeedbackTimer)timer after:(NSTimeInterval)seconds {
    [self performSelector:@selector(feedbackTimer:) withObject:@(timer) afterDelay:seconds];
}
- (void)feedbackCancel:(PortholeFeedbackTimer)timer {
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(feedbackTimer:) object:@(timer)];
}
- (void)feedbackTimer:(NSNumber *)timer { [_feedback timerFired:(PortholeFeedbackTimer)[timer integerValue]]; }

- (void)launchSession:(PortholeLaunchSession *)s step:(NSString *)text routine:(BOOL)routine {
    (void)s; [[self launchWindow] setStep:text]; [[self launchWindow] setProgress:-1];
    if (routine) [_feedback routineStep]; else [_feedback workStep];
}

// An install's window is already showing this app's build: don't put a second window over it.
- (void)launchSessionQuiet:(PortholeLaunchSession *)s {
    (void)s;
    [_feedback quiet];
}

- (void)launchSession:(PortholeLaunchSession *)s progress:(double)fraction {
    (void)s; [[self launchWindow] setProgress:fraction];
}

- (void)launchSession:(PortholeLaunchSession *)s ask:(NSString *)askId text:(NSString *)text choices:(NSArray *)choices {
    [_feedback ask];
    [[self launchWindow] askText:text choices:choices reply:^(NSString *choice) { [s answer:askId choice:choice]; }];
}

- (void)launchSession:(PortholeLaunchSession *)s failed:(NSString *)text detail:(NSString *)detail {
    (void)s;
    [_feedback error];
    if (_preparing) {
        NSString *again = [NSString stringWithFormat:@"Opening %@ will try again.", [self appName]];
        detail = detail.length ? [detail stringByAppendingFormat:@"\n\n%@", again] : again;
        [[self launchWindow] showError:text detail:detail quit:^{ exit(1); }];
        return;
    }
    [[self launchWindow] showError:text detail:detail quit:^{ [NSApp terminate:nil]; }];
}

// --prepare finished: the app is ready for its next launch. If it was opened meanwhile, open it now
// -- as its own process, once this one has quit: the install that runs this one waits for it.
- (void)launchSessionPrepared:(PortholeLaunchSession *)s {
    (void)s;
    if (_openAfterPrepare) PortholeRunDetached([self restartCommand]);
    [_launchWindow close];
    [NSApp terminate:nil];
}


// Setup is done: wear the icon the launcher found and connect as a plain socket launch would.
- (void)launchSession:(PortholeLaunchSession *)s readyWithSocket:(NSString *)socket icon:(NSString *)icon image:(NSString *)image {
    (void)s;
    [_runningImage release]; _runningImage = [image copy];
    [_feedback ready];
    [self wearIcon:icon];
    [self connectToSocket:socket];
}

// Wear the icon the launcher found (the app's own, cached on this Mac) for this run; Finder catches up
// at the next materialize.
- (void)wearIcon:(NSString *)path {
    if (!path.length) return;
    NSImage *appIcon = [[NSImage alloc] initWithContentsOfFile:path];
    if (appIcon) { [NSApp setApplicationIconImage:appIcon]; [appIcon release]; }
}

- (void)connectToSocket:(NSString *)socketPath {
    NSString *mediaPeer = [[self appSlug] stringByAppendingString:@"-xpra.sock"];
    if ([socketPath isAbsolutePath] && [[socketPath lastPathComponent] isEqual:mediaPeer])
        _deviceSocketDirectory = [[socketPath stringByDeletingLastPathComponent] copy];
    // Auto-recovery marker: the launcher's watcher relaunches us iff this file exists
    // when we exit (a lost backend), vs a deliberate Quit (no marker). Derive it from the
    // socket path both sides share; clear any stale one so a past crash can't relaunch us.
    if ([socketPath hasSuffix:@"-xpra.sock"])
        _lostMarker = [[[socketPath substringToIndex:socketPath.length - 10]
                        stringByAppendingString:@"-viewer-lost"] retain];
    else
        _lostMarker = [[socketPath stringByAppendingString:@".viewer-lost"] retain];
    [[NSFileManager defaultManager] removeItemAtPath:_lostMarker error:NULL];

    rds_callbacks cb = {0};
    cb.command_as_meta = PortholeGuestMacKeymapRequested();
    cb.ctx = self;
    cb.new_window = cb_new_window;
    cb.draw = cb_draw;
    cb.lost_window = cb_lost_window;
    cb.clipboard_set_text = cb_clipboard_set_text;
    cb.clipboard_wants_text = cb_clipboard_wants_text;
    cb.open_url = cb_open_url;
    cb.notify = cb_notify;
    cb.notify_rich = cb_notify_rich;
    cb.notify_close = cb_notify_close;
    cb.notify_reply_result = cb_notify_reply_result;
    cb.notification_navigation_available = cb_notification_navigation_available;
    cb.notification_navigation_result = cb_notification_navigation_result;
    cb.file_dialog = cb_file_dialog;
    cb.file_dialog_cancel = cb_file_dialog_cancel;
    const char *nativeUI = getenv("PORTHOLE_NATIVE_UI");
    const char *nativeFonts = getenv("PORTHOLE_NATIVE_UI_FONT");
    const char *sharedFonts = getenv("PORTHOLE_NATIVE_UI_FONT_DIR");
    if ((!nativeUI || strcmp(nativeUI, "0")) && nativeFonts && !strcmp(nativeFonts, "1") && sharedFonts)
        PortholeRegisterSharedFonts([NSString stringWithUTF8String:sharedFonts]);
    if (!nativeUI || strcmp(nativeUI, "0")) {
        cb.native_ui = cb_native_ui;
        cb.native_ui_cancel = cb_native_ui_cancel;
        cb.prepared_print = cb_prepared_print;
    }
    cb.file_reveal = cb_file_reveal;
    cb.open_file = cb_open_file;
    cb.print_file = cb_print_file;
    cb.set_cursor = cb_set_cursor;
    cb.reset_cursor = cb_reset_cursor;
    cb.new_tray = cb_new_tray;
    cb.window_title = cb_window_title;
    cb.window_resized = cb_window_resized;
    cb.window_raise = cb_window_raise;
    cb.audio_out = cb_audio_out;
    cb.disconnected = cb_disconnected;
    _audio = [[PortholeAudioPlayer alloc] init];
    NSNotificationCenter *workspace = [[NSWorkspace sharedWorkspace] notificationCenter];
    [workspace addObserver:self selector:@selector(audioDevicesWillSleep:) name:NSWorkspaceWillSleepNotification object:nil];
    [workspace addObserver:self selector:@selector(audioDevicesDidWake:) name:NSWorkspaceDidWakeNotification object:nil];
    [self refreshSoundOutput];
    _outputRouteTimer = [[NSTimer timerWithTimeInterval:2.0 target:self selector:@selector(refreshSoundOutput:)
        userInfo:nil repeats:YES] retain];
    [[NSRunLoop mainRunLoop] addTimer:_outputRouteTimer forMode:NSRunLoopCommonModes];
    _session = rds_xpra_create([socketPath UTF8String], &cb);
    rds_start(_session);

    NSDictionary *badgeEnv = [[NSProcessInfo processInfo] environment];
    NSString *badgeOverride = badgeEnv[@"PORTHOLE_BADGES"];
    BOOL badges = badgeOverride ? [badgeOverride boolValue] :
        [[[NSBundle mainBundle] objectForInfoDictionaryKey:@"PortholeBadges"] boolValue];
    if (badges) {
        NSString *command = badgeEnv[@"PORTHOLE_BADGE_COMMAND"] ?:
            @"/Applications/Porthole.app/Contents/Resources/engine/bin/porthole-badge-watch";
        _badgeMonitor = [[PortholeBadgeMonitor alloc] initWithCommand:command arguments:@[PortholeAppSlug()]];
        _badgeMonitor.delegate = self;
        [_badgeMonitor start];
    }

    // The shell owns the local clipboard; poll it so a user copy on this machine
    // propagates to the remote (rds_clipboard_changed).
    _pbChangeCount = [[NSPasteboard generalPasteboard] changeCount];
    _pbTimer = [NSTimer timerWithTimeInterval:0.5 target:self selector:@selector(pollPasteboard) userInfo:nil repeats:YES];
    [[NSRunLoop currentRunLoop] addTimer:_pbTimer forMode:NSRunLoopCommonModes];

    // Global hotkeys the app's manifest declares (keyboard.globalHotkeys). Carbon's RegisterEventHotKey
    // works app-wide with no Accessibility permission, which is what a menu-bar app wants. A chord
    // another app already holds is said and skipped; the rest still register.
    _globalHotkeys = [PortholeGlobalHotkeysFromOptions(PortholeKeyboardOptions()) retain];
    if (_globalHotkeys.count) {
        _globalHotkeyRefs = calloc(_globalHotkeys.count, sizeof(EventHotKeyRef));
        EventTypeSpec hkType = { kEventClassKeyboard, kEventHotKeyPressed };
        InstallApplicationEventHandler(&porthole_hotkey_handler, 1, &hkType, self, NULL);
        for (NSUInteger i = 0; i < _globalHotkeys.count; i++) {
            PortholeGlobalHotkey *k = _globalHotkeys[i];
            EventHotKeyID hkID = { 'PHGK', (UInt32)(i + 1) };
            if (RegisterEventHotKey(k.keyCode, k.carbonModifiers, hkID, GetApplicationEventTarget(), 0,
                                    &_globalHotkeyRefs[i]) != noErr) {
                fprintf(stderr, "porthole: global hotkey %s is taken\n", [k.chord UTF8String]);
                _globalHotkeyRefs[i] = NULL;
            }
        }
    }

    // Menu-bar-resident Dock behavior: keep a Dock icon only while a real (titled) window
    // is visible. After Cmd-Q the window closes but the tray keeps us alive -- drop the
    // Dock icon then (become an accessory), and restore it when a window reopens (from the
    // menu-bar extra now, or /Applications later). Driven off window show/close
    // notifications so every path is covered.
    for (NSString *note in @[NSWindowDidBecomeKeyNotification, NSWindowWillCloseNotification])
        [[NSNotificationCenter defaultCenter] addObserver:self
            selector:@selector(scheduleDockSync:) name:note object:nil];

}

// A declared global hotkey: a combo for the app (its next popup brought forward centred, or its main
// window shown first), or a program the preset ships, told the app in front at the press.
- (void)globalHotkeyPressed:(UInt32)index {
    if (index >= _globalHotkeys.count) return;
    PortholeGlobalHotkey *k = _globalHotkeys[index];
    if (k.run) PortholeHotkeyRun(k.run, [[NSWorkspace sharedWorkspace] frontmostApplication]);
    else if (k.popup) [self summonPopupWithSend:k.send];
    else [self focusMainThenSend:k.send];
}

- (void)windowWid:(long)wid resizedTo:(NSSize)size { [_windows[@(wid)] appResizedTo:size]; }

- (void)windowWid:(long)wid retitled:(NSString *)title {
    if (title && _titles[@(wid)]) _titles[@(wid)] = title;
    [self titlesChanged];
}
// The app's titles may say a state its manifest names (1Password's say whether it's locked); a menu
// item marked enabled_when "unlocked" grays out while it is.
- (void)titlesChanged {
    [_staticMenu setAppLocked:PortholeTitlesSayState([_titles allValues], [self manifestStates], @"locked")];
}
- (NSDictionary *)menuManifest { return PortholeMenuManifest(); }
- (NSDictionary *)manifestStates {
    id states = [self menuManifest][@"states"];
    return [states isKindOfClass:[NSDictionary class]] ? states : nil;
}
- (void)newWindowWid:(long)wid frame:(NSRect)frame overrideRedirect:(BOOL)overrideRedirect title:(NSString *)title menuPopupParent:(long)parent xid:(long)xid {
    NSWindow *owner = parent ? [_windows[@(parent)] nativeWindow] : nil;
    NSWindow *soleWindow = _windows.count == 1 ? [_windows[@(_mainWid)] nativeWindow] : nil;
    if ([_menuController hidesBackingPopupForWindow:owner fallbackOwner:soleWindow] ||
        [_hiddenMenuPopups containsObject:@(parent)]) {
        if (!_hiddenMenuPopups) _hiddenMenuPopups = [[NSMutableSet alloc] init];
        [_hiddenMenuPopups addObject:@(wid)];
        return;
    }
    PortholeNewWindowAction action = PortholeNewWindowFor(overrideRedirect, _appShownSomething, [NSApp isActive],
                                                          _launchedAtLogin, _trayPopupPending);
    if (!overrideRedirect) [self appIsUp];
    NSString *tracked = PortholeTrackedTitle(overrideRedirect, title);
    if (tracked) { _titles[@(wid)] = tracked; [self titlesChanged]; }
    // Every window after the main one is positioned at its server (root) position
    // relative to the main window's on-screen content origin. The main window has
    // no parent -> NaN sentinel -> default slot.
    NSPoint parentTopLeft = NSMakePoint(NAN, NAN);
    if (_mainWid)
        parentTopLeft = [_windows[@(_mainWid)] contentTopLeftScreen];
    PortholeWindow *w = [[PortholeWindow alloc] initWithSession:_session wid:wid frame:frame
                        overrideRedirect:overrideRedirect parentTopLeft:parentTopLeft title:title xid:xid];
    _windows[@(wid)] = w;
    [self startAccessibilityIfOffered];
    w.accessibilityMirror = _accessibilityCopy;
    if (!overrideRedirect && !_mainWid) _mainWid = wid;   // first normal window
    w.closeTellsApp = PortholeCloseTellsApp(wid == _mainWid, overrideRedirect);
    if (!overrideRedirect && action == PortholeWindowActivate) {
        [self activateForAppWindow];
        [w showFront];
    } else if (!overrideRedirect) {
        [w.nativeWindow orderFront:nil];
    }
    // A popup was just summoned (a tray item or hotkey marked popup) -> this OR window is it (as
    // 1Password's Quick Access); show it centered (where modern 1Password puts it) rather than
    // at its remote position relative to the main window.
    if (_trayPopupPending && overrideRedirect) {
        [w centerOnScreen];
        [w makeKeyPopup];   // Quick Access owns the keyboard itself (no main window needed)
        _trayPopupPending = NO;
        [[NSRunningApplication currentApplication]
            activateWithOptions:NSApplicationActivateAllWindows | NSApplicationActivateIgnoringOtherApps];
    }
    [w release];   // dictionary retains it
    if (!overrideRedirect) [self scheduleDockSync:nil];
}

- (void)raiseWindowWid:(long)wid {
    // A remote raise changes ordering within the active app. It cannot steal
    // focus from another Mac app.
    if (!_sessionEnded && [NSApp isActive]) [_windows[@(wid)] showFront];
}

- (void)drawWid:(long)wid rect:(NSRect)rect encoding:(NSString *)enc
         pixels:(const void *)pixels length:(size_t)len rowstride:(int)rowstride {
    // The pixel buffer is valid for this synchronous call, so wrap it without a copy.
    NSData *d = [NSData dataWithBytesNoCopy:(void *)pixels length:len freeWhenDone:NO];
    // A tray's icon pixels arrive as draws; the app redraws them to show its state (1Password's
    // lock, Signal's unread count), so show them as drawn. Draws are full frames.
    NSStatusItem *tray = _trays[@(wid)];
    if (tray) {
        _trayArt[@(wid)] = @{ @"data": [NSData dataWithBytes:pixels length:len], @"enc": enc,
                              @"w": @((int)rect.size.width), @"h": @((int)rect.size.height), @"stride": @(rowstride) };
        [self drawTray:wid];
        return;
    }
    [_windows[@(wid)] drawRGB:d rect:rect coding:enc rowstride:rowstride];
}

// A forwarded tray icon has to stand out against the menu bar it's on. Monochrome art becomes a
// template, which AppKit recolours for either bar. Colour art is shown as drawn unless it would blend
// into the bar (1Password's near-white disc, drawn for a dark Linux panel, on a light bar): then its
// light or dark side is flipped, keeping its hues. Redrawn whenever the bar's appearance changes.
- (void)drawTray:(long)wid {
    NSStatusItem *tray = _trays[@(wid)];
    NSDictionary *art = _trayArt[@(wid)];
    if (!tray || !art) return;
    NSString *enc = art[@"enc"];
    int w = [art[@"w"] intValue], h = [art[@"h"] intValue], stride = [art[@"stride"] intValue];
    // The app's own Mac picture for this art, when it ships one (1Password's menu-bar templates).
    double closest = 1;
    NSImage *mac = [[self menubarArt] macPictureFor:
                    [self imageFromCoding:enc pixels:art[@"data"] w:w h:h stride:stride] closest:&closest];
    if (mac) { [tray setImage:mac]; return; }
    if (_menubarArt) NSLog(@"Porthole: menu-bar art: tray art (%s %dx%d) matched none of the app's pictures (closest %.3f)",
                           [enc UTF8String], w, h, closest);
    NSMutableData *px = [[art[@"data"] mutableCopy] autorelease];
    int bpp = stride / MAX(1, w);
    BOOL raw = [enc hasPrefix:@"rgb"] && (bpp == 3 || bpp == 4) && px.length >= (NSUInteger)stride * h;
    BOOL mono = raw && PortholeTrayArtIsMonochrome(px.bytes, w, h, (size_t)stride, bpp);
    BOOL dark = PortholeMenuBarIsDark();
    if (raw && !mono && PortholeTrayArtBlendsWithBar(px.bytes, w, h, (size_t)stride, bpp, dark))
        PortholeTrayArtFlipForBar(px.mutableBytes, w, h, (size_t)stride, bpp, dark);
    NSImage *icon = [self imageFromCoding:enc pixels:px w:w h:h stride:stride];
    if (!icon) return;
    [icon setSize:PortholeTrayArtSize(NSMakeSize(w, h), 1 /* the container renders at 1x: it is not yet told the Mac's backing scale */, PortholeTrayArtMaxHeight)];
    [icon setTemplate:mono];
    [tray setImage:icon];
}

// The app's menu-bar art, which the launcher keeps in the per-user cache; reloaded when it changes.
- (PortholeMenubarArt *)menubarArt {
    NSString *cache = [[[NSProcessInfo processInfo] environment] objectForKey:@"PORTHOLE_USER_ICON_CACHE"];
    if (![cache length]) cache = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Caches/dev.mavergreen.porthole"];
    NSString *dir = [cache stringByAppendingPathComponent:[[self appSlug] stringByAppendingString:@".menubar"]];
    NSDate *d = [[[NSFileManager defaultManager] attributesOfItemAtPath:dir error:NULL] fileModificationDate];
    if (!(d == _menubarArtDate || [d isEqualToDate:_menubarArtDate])) {
        [_menubarArt release]; _menubarArt = [[PortholeMenubarArt artInDirectory:dir] retain];
        [_menubarArtDate release]; _menubarArtDate = [d retain];
    }
    return _menubarArt;
}

- (void)menuBarAppearanceChanged:(NSNotification *)n {
    for (NSNumber *wid in [_trayArt allKeys]) [self drawTray:[wid longValue]];
}

- (PortholeFileDialogs *)fileDialogs {
    if (!_fileDialogs) {
        PortholeFileDialogPanel *panel=[[[PortholeFileDialogPanel alloc] init] autorelease];
        _fileDialogs=[[PortholeFileDialogs alloc] initWithPresenter:panel]; _fileDialogs.delegate=self;
    }
    return _fileDialogs;
}
- (NSWindow *)fileDialogs:(PortholeFileDialogs *)dialogs parentForRequest:(NSDictionary *)request {
    long wid=[request[@"parent_wid"] longValue];
    PortholeWindow *window=_windows[@(wid)];
    if (!window && ![request[@"operation"] isEqual:@"SelectPair"]) window=_windows[@(_mainWid)];
    return window.nativeWindow;
}
- (void)fileDialogs:(PortholeFileDialogs *)dialogs completed:(NSDictionary *)result {
    if (_sessionEnded || !_session) return;
    NSData *data=[NSJSONSerialization dataWithJSONObject:result options:0 error:NULL];
    if(data.length>262144) data=[NSJSONSerialization dataWithJSONObject:@{@"id":result[@"id"],@"response":@2,@"results":@{}} options:0 error:NULL];
    NSString *json=[[[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] autorelease];
    if (json) rds_file_dialog_result(_session,json.UTF8String);
}
- (BOOL)fileDialogs:(PortholeFileDialogs *)dialogs canPresentWithParent:(NSWindow *)parent {
    return ![_nativeUI blocksParent:parent applicationModal:parent == nil] &&
           ![_printSetup blocksParent:parent applicationModal:parent == nil];
}
- (void)nativeUIRequest:(const char *)json {
    if (_sessionEnded || !json) return;
    NSData *data = [[NSString stringWithUTF8String:json] dataUsingEncoding:NSUTF8StringEncoding];
    id envelope = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
    id request = [envelope isKindOfClass:[NSDictionary class]] ? envelope[@"request"] : nil;
    NSString *token = [request isKindOfClass:[NSDictionary class]] ? request[@"request_id"] : nil;
    if (![token isKindOfClass:[NSString class]] || token.length != 32) return;
    BOOL printing = [request[@"kind"] isEqual:@"print"];
    BOOL valid = printing || PortholeValidateNativeUIRequest(request);
    void (^complete)(NSDictionary *) = ^(NSDictionary *reply) {
        if (_sessionEnded || !_session) return;
        NSMutableDictionary *payload = [NSMutableDictionary dictionaryWithDictionary:reply];
        payload[@"request_id"] = token;
        NSData *bytes = [NSJSONSerialization dataWithJSONObject:payload options:0 error:NULL];
        if (!bytes || bytes.length > 262144)
            bytes = [NSJSONSerialization dataWithJSONObject:@{@"outcome":@"cancelled", @"request_id":token}
                                                      options:0 error:NULL];
        NSString *wire = [[[NSString alloc] initWithData:bytes encoding:NSUTF8StringEncoding] autorelease];
        if (wire) rds_native_ui_result(_session, wire.UTF8String);
    };
    id wid = envelope[@"wid"];
    if (!valid || ![wid isKindOfClass:[NSNumber class]] || [wid doubleValue] < 0 ||
        [wid doubleValue] > UINT32_MAX || [wid doubleValue] != (double)[wid unsignedLongLongValue]) {
        complete(@{@"outcome":@"unavailable"});
        return;
    }
    BOOL application = [request[@"scope"] isEqual:@"application"];
    PortholeWindow *window = application ? nil : _windows[@([wid longValue])];
    NSWindow *parent = window.nativeWindow;
    if ([_fileDialogs blocksParent:parent applicationModal:application] ||
        [_printSetup blocksParent:parent applicationModal:application] ||
        (printing && [_nativeUI blocksParent:parent applicationModal:application])) {
        complete(@{@"outcome":@"cancelled"});
        return;
    }
    void (^presented)(void) = ^{
        if (!_sessionEnded && _session) rds_native_ui_presented(_session, token.UTF8String);
    };
    if (printing) {
        if (!_printSetup) _printSetup = [[PortholePrintSetup alloc] initWithSpooler:nil];
        [_printSetup presentRequest:request parent:parent presented:presented completion:complete];
    } else {
        if (!_nativeUI) _nativeUI = [PortholeNativeUIPresenter new];
        [_nativeUI presentRequest:request parent:parent presented:presented completion:complete];
    }
}
- (BOOL)submitPreparedPrint:(NSString *)token pdf:(NSData *)pdf {
    return !_sessionEnded && [_printSetup submitPDF:pdf token:token];
}
- (void)cancelNativeUIRequest:(NSString *)token {
    [_nativeUI cancelRequest:token];
    [_printSetup cancelRequest:token];
}
- (void)lostWid:(long)wid {
    if ([_hiddenMenuPopups containsObject:@(wid)]) {
        [_hiddenMenuPopups removeObject:@(wid)];
        return;
    }
    PortholeWindow *owner = _windows[@(wid)];
    if (owner.nativeWindow) {
        [_nativeUI cancelForParent:owner.nativeWindow];
        [_printSetup cancelForParent:owner.nativeWindow];
    }
    [_fileDialogs cancelParentWid:wid];
    if (wid == _mainWid) _mainWid = 0;
    NSStatusItem *tray = _trays[@(wid)];
    if (tray) {
        [_trayArt removeObjectForKey:@(wid)];
        [[NSStatusBar systemStatusBar] removeStatusItem:tray];
        [_trays removeObjectForKey:@(wid)];
        [self scheduleDockSync:nil];   // the last tray gone with no window open: back to the Dock, or nothing is left to click
        return;
    }
    [_windows[@(wid)] remove];   // now: its last release may wait for the next input event
    [_windows removeObjectForKey:@(wid)];
    [_titles removeObjectForKey:@(wid)];
    [self titlesChanged];
    // A window the remote app removed posts no NSWindowWillClose, so re-check the Dock here too:
    // after the user answers a prompt, 1Password removes it, and we must drop back to the menu bar.
    [self scheduleDockSync:nil];
}

// ---- local clipboard (shell owns NSPasteboard; backend owns the protocol) ----
- (void)pollPasteboard {
    NSInteger cc = [[NSPasteboard generalPasteboard] changeCount];
    if (cc != _pbChangeCount) { _pbChangeCount = cc; rds_clipboard_changed(_session); }
}
- (void)clipboardSetText:(NSData *)utf8 {
    NSString *s = [[[NSString alloc] initWithData:utf8 encoding:NSUTF8StringEncoding] autorelease];
    NSPasteboard *pb = [NSPasteboard generalPasteboard];
    [pb clearContents];
    if (s) [pb setString:s forType:NSPasteboardTypeString];
    _pbChangeCount = pb.changeCount;   // don't let our own write look like a user copy
}
- (void)clipboardWantsText {
    NSString *s = [[NSPasteboard generalPasteboard] stringForType:NSPasteboardTypeString];
    NSData *d = [s dataUsingEncoding:NSUTF8StringEncoding];
    rds_provide_clipboard_text(_session, d.length ? d.bytes : NULL, d.length);
}

// ---- open-url (remote link -> Mac default application) ----
- (void)openURL:(NSString *)urlString {
    NSURL *url = [NSURL URLWithString:urlString];
    NSString *scheme = [[url scheme] lowercaseString];
    // Installed custom schemes can trigger arbitrary application commands.
    NSArray *externalSchemes = @[@"http", @"https", @"ftp", @"mailto", @"tel", @"sms", @"webcal", @"webcals"];
    if (scheme && [externalSchemes containsObject:scheme]) {
        [[NSWorkspace sharedWorkspace] openURL:url];
    } else {
        NSLog(@"open-url: refusing unsupported URL scheme");
    }
}

- (void)revealLinuxPaths:(NSArray *)paths folders:(BOOL)folders {
    NSMutableArray *urls = [NSMutableArray arrayWithCapacity:paths.count];
    for (NSString *path in paths) {
        NSURL *url = PortholeMacURLForLinuxPath(path);
        BOOL directory = NO;
        if (!url || ![[NSFileManager defaultManager] fileExistsAtPath:url.path isDirectory:&directory]) return;
        if (folders) {
            NSNumber *package = nil;
            if (!directory || ![url getResourceValue:&package forKey:NSURLIsPackageKey error:NULL] || package.boolValue) return;
        }
        [urls addObject:url];
    }
    if (!folders) {
        [[NSWorkspace sharedWorkspace] activateFileViewerSelectingURLs:urls];
        return;
    }
    // Address Finder with an explicit window target. Passing a path to the
    // normal URL launcher can run the default handler for that path.
    NSString *script = @"on run paths\n"
        "tell application id \"com.apple.finder\"\n"
        "activate\n"
        "repeat with folderPath in paths\n"
        "set folderAlias to POSIX file (contents of folderPath) as alias\n"
        "set folderWindow to make new Finder window\n"
        "set target of folderWindow to folderAlias\n"
        "end repeat\n"
        "end tell\n"
        "end run";
    NSMutableArray *arguments = [NSMutableArray arrayWithArray:@[@"/usr/bin/osascript", @"-e", script]];
    for (NSURL *url in urls) [arguments addObject:url.path];
    PortholeRunDetached(arguments);
}

// ---- notification (remote app notification -> Notification Center) ----
- (PortholeNotifications *)notificationBridge {
    if (!_notifications) {
        _notifications = [[PortholeNotifications alloc] initWithCenter:[NSUserNotificationCenter defaultUserNotificationCenter]];
        _notifications.delegate = self;
    }
    return _notifications;
}
- (NSArray *)restartCommand {
    NSArray *navigation = PortholeNavigationRestartCommand(getpid(), [[NSBundle mainBundle] bundlePath],
        _notificationNavigation.request, _notificationNavigation.target);
    return navigation ?: PortholeRestartCommand(getpid(), [[NSBundle mainBundle] bundlePath]);
}
- (PortholeNotificationNavigation *)navigationBridge {
    if (!_notificationNavigation) {
        _notificationNavigation = [[PortholeNotificationNavigation alloc] init];
        _notificationNavigation.delegate = self;
    }
    return _notificationNavigation;
}
- (void)notifications:(PortholeNotifications *)notes resumeTarget:(NSString *)target request:(NSString *)request {
    (void)notes;
    if (_preparing) _openAfterPrepare = YES;
    [[self navigationBridge] resumeTarget:target request:request];
}
- (void)notificationNavigation:(PortholeNotificationNavigation *)navigation sendRequest:(NSString *)request target:(NSString *)target {
    if (_session && !_sessionEnded) rds_notification_navigate(_session, [request UTF8String], [target UTF8String]);
    else [navigation resultRequest:request status:@"unavailable"];
}
- (void)notificationNavigationDidOpen:(PortholeNotificationNavigation *)navigation {
    (void)navigation;
    _launchedAtLogin = NO;
    [self activateForAppWindow];
    // Signal resolved and opened the saved target. A client-side hidden main
    // window still needs to be exposed; a tray toggle could hide it again.
    if (_mainWid && _windows[@(_mainWid)]) [_windows[@(_mainWid)] showFront];
}
- (void)notificationNavigationOpenApp:(PortholeNotificationNavigation *)navigation {
    (void)navigation;
    [self notifications:_notifications activatedID:0 hasDefaultAction:NO];
}
- (void)notifyID:(uint32_t)nid replaces:(uint32_t)replaces summary:(NSString *)summary body:(NSString *)body defaultAction:(BOOL)hasDefault replyToken:(NSString *)token navigationTarget:(NSString *)target {
    [[self notificationBridge] showID:nid replaces:replaces summary:summary body:body defaultAction:hasDefault replyToken:token navigationTarget:target];
}
- (void)closeNotificationID:(uint32_t)nid { [_notifications closeID:nid]; }

- (void)notifications:(PortholeNotifications *)notes activatedID:(uint32_t)nid hasDefaultAction:(BOOL)hasDefault {
    (void)notes;
    if (!hasDefault) {
        if (_preparing) { _openAfterPrepare = YES; return; }
        _launchedAtLogin = NO;
        if (_session && _appShownSomething) [self menuOpenMain:nil];
        else [self activateForAppWindow]; // ordinary startup will show its first window
        return;
    }
    // Focus can make the app close this notification. Send its action first.
    rds_notification_action(_session, nid, "default");
    [self activateForAppWindow];
    if (_mainWid && _windows[@(_mainWid)]) [_windows[@(_mainWid)] showFront];
    // The action itself reopens a hidden remote window; a tray toggle could hide it again.
}

- (void)notifications:(PortholeNotifications *)notes invokedID:(uint32_t)nid action:(NSString *)action {
    (void)notes;
    if (_session && !_sessionEnded) rds_notification_action(_session,nid,action.UTF8String);
}
- (void)notifications:(PortholeNotifications *)notes repliedID:(uint32_t)nid token:(NSString *)token text:(NSString *)text {
    if (_session) rds_notification_reply(_session, nid, [token UTF8String], [text UTF8String]);
    else [notes replyResultID:nid token:token status:@"unknown"];
}

- (void)notifications:(PortholeNotifications *)notes recoverReplyText:(NSString *)text status:(NSString *)status {
    (void)notes;
    if (!_replyRecoveryWindows) _replyRecoveryWindows = [[NSMutableSet alloc] init];
    PortholeReplyRecovery *recovery = [[[PortholeReplyRecovery alloc] initWithText:text status:status] autorelease];
    recovery.delegate = self;
    [_replyRecoveryWindows addObject:recovery];
    [self activateForAppWindow];
    [recovery showWindow:nil];
}
- (void)replyRecoveryOpenApp:(PortholeReplyRecovery *)recovery {
    (void)recovery;
    if (_sessionEnded) {
        // The old connection and numeric IDs are unusable. A user-requested new
        // instance runs this bundle's normal launcher and establishes a session.
        [[NSWorkspace sharedWorkspace] launchApplicationAtURL:[[NSBundle mainBundle] bundleURL]
            options:NSWorkspaceLaunchNewInstance configuration:@{} error:NULL];
    } else [self notifications:_notifications activatedID:0 hasDefaultAction:NO];
}
- (void)replyRecoveryClosed:(PortholeReplyRecovery *)recovery {
    recovery.delegate = nil;
    [_replyRecoveryWindows removeObject:recovery];
    if (_sessionEnded && !_replyRecoveryWindows.count) [NSApp terminate:nil];
}

- (void)notifications:(PortholeNotifications *)notes dismissedID:(uint32_t)nid {
    (void)notes;
    if (_session) rds_notification_close(_session, nid, 2);
}

// ---- open-file (remote download/attachment -> local open) ----
- (void)openFileNamed:(NSString *)filename mimetype:(NSString *)mimetype data:(NSData *)data {
    (void)mimetype;
    // lastPathComponent strips any directory parts -> no path traversal from a
    // remote-supplied name. Refuse obviously-executable types so a remote request
    // can't drop and launch code (the file:-analogue of open_url's scheme vetting).
    NSString *base = [filename lastPathComponent];
    if (!base.length) base = @"download";
    static NSSet *blocked;
    if (!blocked) blocked = [[NSSet alloc] initWithObjects:
        @"app", @"command", @"sh", @"bash", @"zsh", @"scpt", @"scptd", @"applescript",
        @"terminal", @"tool", @"action", @"workflow", @"pkg", @"mpkg", @"dmg", @"jar", nil];
    NSString *ext = [[base pathExtension] lowercaseString];
    if ([blocked containsObject:ext]) {
        NSLog(@"open-file: refusing executable type .%@ (%@)", ext, base);
        return;
    }
    NSString *dir = [NSTemporaryDirectory() stringByAppendingPathComponent:@"Porthole-files"];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:NULL];
    NSString *path = [dir stringByAppendingPathComponent:base];
    if ([data writeToFile:path atomically:YES]) {
        [[NSWorkspace sharedWorkspace] openFile:path];
    } else {
        NSLog(@"open-file: failed to write %@", path);
    }
}

// ---- print-file (remote print job -> local print system) ----
- (void)printFileNamed:(NSString *)filename mimetype:(NSString *)mimetype data:(NSData *)data {
    (void)mimetype;
    NSString *base = [filename lastPathComponent];
    if (!base.length) base = @"document";
    NSString *dir = [NSTemporaryDirectory() stringByAppendingPathComponent:@"Porthole-print"];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:NULL];
    NSString *path = [dir stringByAppendingPathComponent:base];
    if (![data writeToFile:path atomically:YES]) { NSLog(@"print-file: failed to write %@", path); return; }
    // Hand the document (PDF/PostScript) to CUPS via `lp` -- the user already chose
    // Print in the app. "--" guards against a name that looks like an option.
    @try {
        [NSTask launchedTaskWithLaunchPath:@"/usr/bin/lp" arguments:@[@"--", path]];
    } @catch (NSException *e) {
        NSLog(@"print-file: lp failed: %@", e);
    }
}

// ---- cursor (remote pointer shape -> NSCursor) ----
- (void)setCursorWidth:(int)w height:(int)h xhot:(int)xhot yhot:(int)yhot bgra:(NSData *)bgra {
    if (w <= 0 || h <= 0 || (NSUInteger)(w * h * 4) > bgra.length) return;
    NSBitmapImageRep *rep = [[[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL
        pixelsWide:w pixelsHigh:h bitsPerSample:8 samplesPerPixel:4 hasAlpha:YES isPlanar:NO
        colorSpaceName:NSCalibratedRGBColorSpace bytesPerRow:w * 4 bitsPerPixel:32] autorelease];
    const uint8_t *s = bgra.bytes; uint8_t *d = [rep bitmapData];
    for (int i = 0; i < w * h; i++) {   // premultiplied BGRA -> RGBA
        d[i*4+0] = s[i*4+2]; d[i*4+1] = s[i*4+1]; d[i*4+2] = s[i*4+0]; d[i*4+3] = s[i*4+3];
    }
    NSImage *img = [[[NSImage alloc] initWithSize:NSMakeSize(w, h)] autorelease];
    [img addRepresentation:rep];
    NSCursor *c = [[[NSCursor alloc] initWithImage:img hotSpot:NSMakePoint(xhot, yhot)] autorelease];
    for (PortholeWindow *win in [_windows allValues]) [win setAppCursor:c];
}
- (void)resetCursor {
    for (PortholeWindow *win in [_windows allValues]) [win setAppCursor:nil];
}

// ---- system tray (remote app tray icon -> Mac menu-bar item) ----
- (void)newTrayWid:(long)wid w:(int)w h:(int)h {
    (void)w; (void)h;
    [self appIsUp];
    NSStatusItem *item = [[NSStatusBar systemStatusBar] statusItemWithLength:NSSquareStatusItemLength];
    [item setHighlightMode:YES];
    [item setMenu:[self buildTrayMenu]];   // native click -> menu, like macOS 1Password
    _trays[@(wid)] = item;
}
// The display name of the app this viewer was stamped for (CFBundleName ==
// PORTHOLE_APP_NAME). The minimal per-app switch keys off it; the generator will later
// replace this with real per-app config.
- (NSString *)appDisplayName {
    NSString *n = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleName"];
    return n.length ? n : [[NSProcessInfo processInfo] processName];
}
// The app IDENTITY slug (e.g. "1password"): the last component of the bundle id
// (dev.mavergreen.porthole.<slug>). Per-app behavior + the menu socket key off THIS,
// so a display name like "Linux 1Password" doesn't change identity or routing.
- (NSString *)appSlug {
    return PortholeAppSlug();
}

// The menu the menu-bar item pops: Open <name>, the items the app's manifest declares (1Password's
// mirror its native menu: Open Quick Access / Lock / Settings), then Quit.
- (NSMenu *)buildTrayMenu {
    NSMenu *m = [[[NSMenu alloc] initWithTitle:[self appDisplayName]] autorelease];
    [m setDelegate:self];   // menuNeedsUpdate: enables Lock by the app's real state
    [m setAutoenablesItems:NO];
    // Lay the shortcut out ourselves (attributed title + right tab stop) so the key
    // equivalents right-align in a column, like modern macOS. Use the menu's OWN font.
    NSFont *mfont = [m font] ?: [NSFont menuFontOfSize:0];
    NSDictionary *fa = @{NSFontAttributeName: mfont};
    NSArray *declared = PortholeTrayMenuItemsFromManifest([self menuManifest]);
    CGFloat widest = 0, widestLabel = 0;
    for (PortholeTrayMenuItem *it in declared) {
        widest = MAX(widest, [it.title ?: @"" sizeWithAttributes:fa].width);
        widestLabel = MAX(widestLabel, [it.shortcutLabel ?: @"" sizeWithAttributes:fa].width);
    }
    CGFloat tabLoc = widest + 24 + widestLabel;
    [m setMinimumWidth:tabLoc + 24];
    [self addItemTo:m title:[@"Open " stringByAppendingString:[self appDisplayName]]
           shortcut:nil action:@selector(menuOpenMain:) tabLoc:tabLoc];
    // The app's own items (its manifest's trayMenu): each sends its combo, as a menu item's send does.
    [_trayItems release];
    _trayItems = [declared retain];
    // Declared items sit between Open and Quit exactly as declared; with none, a separator does.
    for (NSUInteger i = 0; i < declared.count; i++) {
        PortholeTrayMenuItem *it = declared[i];
        if (it.separator) { [m addItem:[NSMenuItem separatorItem]]; continue; }
        NSMenuItem *item = [self addItemTo:m title:it.title shortcut:it.shortcutLabel
                                    action:@selector(menuTrayItem:) tabLoc:tabLoc];
        [item setRepresentedObject:@(i)];
    }
    if (!declared.count) [m addItem:[NSMenuItem separatorItem]];
    [self addItemTo:m title:@"Quit" shortcut:nil action:@selector(menuQuit:) tabLoc:tabLoc];
    return m;
}
// Add a menu item. EVERY item gets an attributed title with the same menu font, so
// rows render uniformly (mixing attributed and plain titles looked uneven). When
// `shortcut` is given we append "<tab>shortcut" with a RIGHT tab stop at tabLoc so
// shortcuts right-align in a column (see buildTrayMenu).
- (NSMenuItem *)addItemTo:(NSMenu *)m title:(NSString *)title shortcut:(NSString *)sc
           action:(SEL)action tabLoc:(CGFloat)tabLoc {
    NSMenuItem *it = [m addItemWithTitle:title action:action keyEquivalent:@""];
    [it setTarget:self];
    NSMutableParagraphStyle *ps = [[[NSMutableParagraphStyle alloc] init] autorelease];
    if (sc.length)
        [ps setTabStops:@[[[[NSTextTab alloc] initWithType:NSRightTabStopType location:tabLoc] autorelease]]];
    NSString *str = sc.length ? [title stringByAppendingFormat:@"\t%@", sc] : title;
    NSAttributedString *as = [[[NSAttributedString alloc] initWithString:str
        attributes:@{NSFontAttributeName: ([m font] ?: [NSFont menuFontOfSize:0]),
                     NSParagraphStyleAttributeName: ps}] autorelease];
    [it setAttributedTitle:as];
    return it;
}
// A declared item's enabledWhen (as on a modern Mac, 1Password's Lock grays out while it's locked).
- (void)menuNeedsUpdate:(NSMenu *)menu {
    for (NSMenuItem *item in [menu itemArray]) {
        NSNumber *index = [[item representedObject] isKindOfClass:[NSNumber class]] ? [item representedObject] : nil;
        if (!index || [index unsignedIntegerValue] >= _trayItems.count) continue;
        PortholeTrayMenuItem *it = _trayItems[[index unsignedIntegerValue]];
        [item setEnabled:PortholeEnabledWhen(it.enabledWhen, [_titles allValues], [self manifestStates])];
    }
    NSMenuItem *upd = [menu itemWithTag:2];
    if (!upd) return;
    NSString *cache = [[[NSProcessInfo processInfo] environment][@"PORTHOLE_CACHE_DIR"] length]
        ? [[NSProcessInfo processInfo] environment][@"PORTHOLE_CACHE_DIR"]
        : [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Caches/Porthole"];
    switch (PortholeUpdateItemFor(_runningImage, PortholeRecordedImage(cache, [self appSlug]),
                                  [[NSFileManager defaultManager] fileExistsAtPath:[self updaterPath]])) {
        case PortholeUpdateItemHidden: [upd setHidden:YES]; break;
        case PortholeUpdateItemCheck:
            [upd setHidden:NO]; [upd setTitle:@"Check for Updates\u2026"]; [upd setAction:@selector(menuCheckForUpdates:)]; break;
        case PortholeUpdateItemRestart:
            [upd setHidden:NO]; [upd setTitle:@"Restart to Update"]; [upd setAction:@selector(menuRestartToUpdate:)]; break;
    }
}
// The app's own About can travel on the live menu connection.
- (void)menuAboutApp:(id)s {
    (void)s;
    if ([_remoteMenu invokeAppAction:@"about"]) return;
    NSString *launcher = [[[NSBundle mainBundle] resourcePath]
                          stringByAppendingPathComponent:[@"bin" stringByAppendingPathComponent:[self appSlug]]];
    PortholeRunDetached(@[launcher, @"--about"]);
}
// This preset's Sparkle updater, where shipyard installs it (its registry's updater-app).
- (NSString *)updaterPath {
    return [NSString stringWithFormat:@"/Library/Application Support/Mavergreen/%@-updater.app", [self appSlug]];
}
// A check the user asked for: --user shows the updater's dialog, even "You're up to date".
- (void)menuCheckForUpdates:(id)s {
    (void)s;
    [NSTask launchedTaskWithLaunchPath:@"/usr/bin/open" arguments:@[@"-a", [self updaterPath], @"--args", @"--user"]];
}
// Quit (cleanly, so the recovery watcher stays down) and reopen: the launcher moves the container to
// the newer image the install built.
- (void)menuRestartToUpdate:(id)s {
    (void)s;
    PortholeRunDetached([self restartCommand]);
    [NSApp terminate:nil];
}

// ---- native main menu bar (App / Edit / Window), engine-wide default -------------
// Porthole had only NSApplication's bare default menu. This gives every viewer real
// menus: standard App items, and an Edit/Window set whose ⌘-shortcuts are the native
// source of truth -- AppKit's performKeyEquivalent fires these BEFORE the window's
// keyDown, so clicks and keystrokes use the same command. Edit items forward
// a guest shortcut when a Porthole window owns the keyboard.
// (Per-app menu manifests + auto-derivation come later.)
- (void)editWindowChanged:(NSNotification *)note {
    [_menuController setLocalEditing:!PortholeIsGuestWindow(note.object)];
}
// A preset that opts into accessibility has the launcher forward the app's porthole-a11y socket
// (before the app's first window). One client asks for every window, and one copy of the app's
// tree answers for them all, kept current by the app's events; nothing the Mac asks waits on the
// app. Asking for the focus at once connects, so the app's events flow from the start.
- (void)startAccessibilityIfOffered {
    if (_accessibility) return;
    NSString *path = PortholeAccessibilitySocketPath([self appSlug], [[NSProcessInfo processInfo] environment]);
    struct stat info;
    if (lstat(path.fileSystemRepresentation, &info) || !S_ISSOCK(info.st_mode)) return;
    _accessibility = [[PortholeAccessibilityClient alloc] initWithSocketPath:path];
    _accessibilityCopy = [[PortholeAccessibilityMirror alloc] initWithClient:_accessibility];
    __block PortholeAppDelegate *delegate = self;   // the delegate outlives the client and the copy
    _accessibility.eventHandler = ^(NSArray *events) { [delegate accessibilityEvents:events]; };
    _accessibilityCopy.changed = ^(NSString *ref, NSString *what) { [delegate accessibilityChanged:ref what:what]; };
    // `kill -USR1 <viewer pid>` puts the question costs in the log (syslog / Console).
    [_accessibility logStatsOnSignal:SIGUSR1 to:^(NSString *line) { NSLog(@"%@", line); }];
    [_accessibility send:@{@"op": @"focus"} reply:^(NSDictionary *reply) { [delegate accessibilityFocusFound:reply]; }];
    for (PortholeWindow *w in [_windows allValues]) w.accessibilityMirror = _accessibilityCopy;
}
- (void)accessibilityEvents:(NSArray *)events {
    [PortholeAccessibilityElement applyEvents:events toMirror:_accessibilityCopy];
}
// What had focus when the viewer connected, unless an event has said since.
- (void)accessibilityFocusFound:(NSDictionary *)reply {
    NSDictionary *event = [PortholeWindow accessibilityFocusEventFromReply:reply mirror:_accessibilityCopy];
    if (event) [self accessibilityEvents:@[event]];
}
// A change in the copy, told to the window it is about; focus nobody claims, to the focused window.
- (void)accessibilityChanged:(NSString *)ref what:(NSString *)what {
    [PortholeWindow accessibilityChanged:ref what:what inWindows:[_windows allValues]
                                fallback:[self keyOPWindow] ?: (_mainWid ? _windows[@(_mainWid)] : nil)];
}
- (PortholeWindow *)keyOPWindow {
    for (PortholeWindow *w in [_windows allValues]) if ([w isKeyWindow]) return w;
    return nil;
}
- (BOOL)usesGuestMacKeymap {
    return _remoteMenu.guestMacKeymapActive;
}
- (BOOL)usesGuestMacTextEditing {
    return _remoteMenu.guestMacTextEditingActive;
}
- (void)editCommand:(NSString *)command nativeAction:(SEL)action
                key:(NSString *)key shift:(BOOL)shift sender:(id)sender {
    PortholeWindow *window = [self keyOPWindow];
    if (!window) {
        [NSApp sendAction:action to:nil from:sender];
        return;
    }
    if ([command isEqualToString:@"paste"]) [self pollPasteboard];
    if ([self usesGuestMacKeymap]) {
        NSArray *mods = shift ? @[@"shift", @"mod4"] : @[@"mod4"];
        [window sendCombo:mods keyname:key keyval:[key characterAtIndex:0]];
        return;
    }
    id editing = PortholeKeyboardOptions()[@"editing"];
    id binding = [editing isKindOfClass:[NSDictionary class]] ? editing[command] : nil;
    if (!binding) {
        NSString *chord = PortholeShortcutChord(key, NSCommandKeyMask | (shift ? NSShiftKeyMask : 0));
        binding = PortholeShortcutBindings()[chord];
    }
    if ([binding isKindOfClass:[NSString class]] && [binding length] && ![binding hasPrefix:@"@"]) {
        [self invokeSendString:binding];
    } else {
        [window sendControlShortcut:key keyval:[key characterAtIndex:0] shift:shift];
    }
}
- (void)menuCut:(id)s       { [self editCommand:@"cut" nativeAction:@selector(cut:) key:@"x" shift:NO sender:s]; }
- (void)menuCopy:(id)s      { [self editCommand:@"copy" nativeAction:@selector(copy:) key:@"c" shift:NO sender:s]; }
- (void)menuPaste:(id)s     { [self editCommand:@"paste" nativeAction:@selector(paste:) key:@"v" shift:NO sender:s]; }
- (void)menuSelectAll:(id)s { [self editCommand:@"selectAll" nativeAction:@selector(selectAll:) key:@"a" shift:NO sender:s]; }
- (void)menuUndo:(id)s      { [self editCommand:@"undo" nativeAction:@selector(undo:) key:@"z" shift:NO sender:s]; }
- (void)menuRedo:(id)s      { [self editCommand:@"redo" nativeAction:@selector(redo:) key:@"z" shift:YES sender:s]; }
- (void)menuQuitShortcut:(id)sender {
    // An app whose manifest says so stays resident on ⌘Q, as 1Password for Mac does, so its global
    // hotkeys still answer.
    id closes = [self menuManifest][@"commandQClosesWindow"];
    if ([closes isKindOfClass:[NSNumber class]] && [closes boolValue]) [[NSApp keyWindow] performClose:nil];
    else [NSApp terminate:sender];
}
- (NSMenuItem *)item:(NSMenu *)m title:(NSString *)t action:(SEL)a key:(NSString *)k target:(id)tg {
    NSMenuItem *it = [m addItemWithTitle:t action:a keyEquivalent:k];
    [it setTarget:tg];
    return it;
}
// Perform a menu.json action string: a native pseudo-action (@about/.../@quit) or a
// forwarded key combo sent to the focused window. (Extracted from menuManifestAction:
// so PortholeStaticMenuProducer can invoke by nodeId.)
- (void)invokeSendString:(NSString *)send {
    if (![send isKindOfClass:[NSString class]] || !send.length) return;
    if ([send hasPrefix:@"@"]) {
        if ([send isEqualToString:@"@about"])    [NSApp orderFrontStandardAboutPanel:nil];
        else if ([send isEqualToString:@"@hide"])     [NSApp hide:nil];
        else if ([send isEqualToString:@"@minimize"]) [[NSApp keyWindow] performMiniaturize:nil];
        else if ([send isEqualToString:@"@zoom"])     [[NSApp keyWindow] performZoom:nil];
        else if ([send isEqualToString:@"@close"])    [[NSApp keyWindow] performClose:nil];
        else if ([send isEqualToString:@"@quit"])     [NSApp terminate:nil];
        return;
    }
    [self sendString:send toWindow:[self keyOPWindow]];
}
// A combo such as "ctrl+shift+l" to `window`, as the app's key bindings take it.
- (void)sendString:(NSString *)send toWindow:(PortholeWindow *)window {
    if (![send isKindOfClass:[NSString class]] || !send.length || [send hasPrefix:@"@"]) return;
    NSArray *parts = [send componentsSeparatedByString:@"+"];
    NSMutableArray *mods = [NSMutableArray array];
    for (NSUInteger i = 0; i + 1 < parts.count; i++) {
        NSString *m = [parts[i] lowercaseString];
        if ([m isEqualToString:@"ctrl"] || [m isEqualToString:@"control"]) [mods addObject:@"control"];
        else if ([m isEqualToString:@"shift"]) [mods addObject:@"shift"];
        else if ([m isEqualToString:@"alt"] || [m isEqualToString:@"mod1"] || [m isEqualToString:@"option"]) [mods addObject:@"mod1"];
        // Super, as the viewer sends Command to a guest whose keymap takes it.
        else if ([m isEqualToString:@"super"] || [m isEqualToString:@"mod4"]) [mods addObject:@"mod4"];
    }
    NSString *bindingKey = [parts lastObject];
    NSString *key = PortholeKeysymForChordName(bindingKey) ?: bindingKey;
    uint32_t keyval = 0;
    if ([key isEqualToString:@"comma"])       keyval = ',';
    else if ([key isEqualToString:@"period"]) keyval = '.';
    else if ([key isEqualToString:@"space"])  keyval = ' ';
    else if (key.length == 1)                 keyval = [key characterAtIndex:0];
    [window sendCombo:mods keyname:key keyval:keyval];
}
- (void)portholeUnmatchedShortcut:(NSEvent *)event {
    if (![self keyOPWindow]) return;
    NSString *key = event.charactersIgnoringModifiers;
    NSString *chord = PortholeShortcutChord(key, event.modifierFlags);
    if (!chord) return;
    id binding = PortholeShortcutBindings()[chord];
    if (![binding isKindOfClass:[NSString class]] || ![binding length] || [binding hasPrefix:@"@"]) return;
    if (![_menuController hasCommandShortcut:key modifiers:event.modifierFlags]) [self invokeSendString:binding];
}

- (NSMenu *)buildMainMenu {
    NSString *app = [self appDisplayName];
    NSMenu *main = [[[NSMenu alloc] initWithTitle:@""] autorelease];

    // App menu (AppKit names it from CFBundleName; first submenu is the app menu).
    NSMenuItem *appHolder = [main addItemWithTitle:@"" action:NULL keyEquivalent:@""];
    NSMenu *appMenu = [[[NSMenu alloc] initWithTitle:app] autorelease];
    // An app whose own About can be opened directly (its conf's ABOUT_CMD) shows that one.
    if ([[[NSBundle mainBundle] objectForInfoDictionaryKey:@"PortholeHasAbout"] boolValue])
        [self item:appMenu title:[@"About " stringByAppendingString:app]
             action:@selector(menuAboutApp:) key:@"" target:self];
    else
        [self item:appMenu title:[@"About " stringByAppendingString:app]
             action:@selector(orderFrontStandardAboutPanel:) key:@"" target:nil];
    // Check for Updates… / Restart to Update; menuNeedsUpdate: decides which, as the menu opens.
    [[self item:appMenu title:@"Check for Updates\u2026" action:@selector(menuCheckForUpdates:) key:@"" target:self] setTag:2];
    [appMenu setDelegate:self];
    [appMenu addItem:[NSMenuItem separatorItem]];
    [self item:appMenu title:[@"Hide " stringByAppendingString:app] action:@selector(hide:) key:@"h" target:nil];
    NSMenuItem *hideOthers = [self item:appMenu title:@"Hide Others"
        action:@selector(hideOtherApplications:) key:@"h" target:nil];
    [hideOthers setKeyEquivalentModifierMask:NSCommandKeyMask | NSAlternateKeyMask];
    [self item:appMenu title:@"Show All" action:@selector(unhideAllApplications:) key:@"" target:nil];
    [appMenu addItem:[NSMenuItem separatorItem]];
    [self item:appMenu title:[@"Quit " stringByAppendingString:app]
         action:@selector(menuQuitShortcut:) key:@"q" target:self];
    [appHolder setSubmenu:appMenu];

    // Edit menu -- ⌘-shortcuts forwarded to the focused viewer window.
    NSMenuItem *editHolder = [main addItemWithTitle:@"Edit" action:NULL keyEquivalent:@""];
    NSMenu *edit = [[[NSMenu alloc] initWithTitle:@"Edit"] autorelease];
    [self item:edit title:@"Undo" action:@selector(menuUndo:) key:@"z" target:self];
    NSMenuItem *redo = [self item:edit title:@"Redo" action:@selector(menuRedo:) key:@"z" target:self];
    [redo setKeyEquivalentModifierMask:NSCommandKeyMask | NSShiftKeyMask];
    [edit addItem:[NSMenuItem separatorItem]];
    [self item:edit title:@"Cut"   action:@selector(menuCut:)   key:@"x" target:self];
    [self item:edit title:@"Copy"  action:@selector(menuCopy:)  key:@"c" target:self];
    [self item:edit title:@"Paste" action:@selector(menuPaste:) key:@"v" target:self];
    [edit addItem:[NSMenuItem separatorItem]];
    [self item:edit title:@"Select All" action:@selector(menuSelectAll:) key:@"a" target:self];
    [editHolder setSubmenu:edit];

    // Per-app menus from the bundled menu.json (generator-emitted, app-authored) are
    // inserted between Edit and Window by the live menu bridge (setUpMenuBridge), so
    // every viewer keeps the standard menus and gains its own (e.g. CLion's
    // File/View/Navigate/Run, 1Password's Lock/Quick Access).

    // Window menu -- standard NSWindow actions via the responder chain.
    NSMenuItem *winHolder = [main addItemWithTitle:@"Window" action:NULL keyEquivalent:@""];
    NSMenu *win = [[[NSMenu alloc] initWithTitle:@"Window"] autorelease];
    [self item:win title:@"Minimize" action:@selector(performMiniaturize:) key:@"m" target:nil];
    [self item:win title:@"Zoom" action:@selector(performZoom:) key:@"" target:nil];
    [win addItem:[NSMenuItem separatorItem]];
    [self item:win title:@"Close" action:@selector(performClose:) key:@"w" target:nil];
    [winHolder setSubmenu:win];
    [NSApp setWindowsMenu:win];

    return main;
}
// Wire the live menu bridge: static producer (bundled menu.json) as the baseline,
// remote producer (the container's menu daemon over a Unix socket) as the upgrade.
- (void)setUpMenuBridge {
    NSMenu *main = [NSApp mainMenu];
    NSMenuItem *winHolder = nil;
    for (NSMenuItem *it in [main itemArray]) if ([[it title] isEqualToString:@"Window"]) winHolder = it;
    if (!winHolder) return;
    _menuController = [[PortholeMenuController alloc] initWithMainMenu:main windowHolder:winHolder];
    id closeBinding = PortholeShortcutBindings()[@"cmd+w"];
    [_menuController setGuestCloseShortcutEnabled:[closeBinding isKindOfClass:[NSString class]] &&
        [closeBinding length] && ![closeBinding hasPrefix:@"@"]];

    NSString *jsonPath = [[NSBundle mainBundle] pathForResource:@"menu" ofType:@"json"];
    _staticMenu = [[PortholeStaticMenuProducer alloc] initWithJSONPath:jsonPath invoker:self];

    NSString *sock = PortholeMenuSocketPath([self appSlug], [[NSProcessInfo processInfo] environment]);
    _remoteMenu = [[PortholeRemoteMenuProducer alloc] initWithSocketPath:sock];
    _remoteMenu.allowsGuestMacKeymap = PortholeGuestMacKeymapRequested();

    [_menuController useStaticProducer:_staticMenu remoteProducer:_remoteMenu];
}
// Summon a popup the app opens on a combo (as 1Password's Quick Access on Ctrl+Shift+Space), sent to
// the focused main window. Flag the next OR window to be centered.
- (void)summonPopupWithSend:(NSString *)send {
    PortholeWindow *mainWin = _mainWid ? _windows[@(_mainWid)] : nil;
    if (!mainWin) return;
    // Do NOT activate the whole app -- that foregrounds the (backgrounded) main
    // window too. Only the Quick Access panel should come forward: it does so itself
    // when it maps (makeKeyPopup -> orderFrontRegardless + becomes key).
    _trayPopupPending = YES;
    // Focus the app server-side WITHOUT showing our main window (rds_window_focus,
    // not showFront), so summoning the popup doesn't raise or reopen the main window.
    rds_window_focus_gained(_session, _mainWid);
    [self sendString:send toWindow:mainWin];
}
// Bring the main window forward, then send it a combo (as a menu item's "send" does).
- (void)focusMainThenSend:(NSString *)send {
    PortholeWindow *mainWin = _mainWid ? _windows[@(_mainWid)] : nil;
    if (!mainWin) return;
    [self activateForAppWindow];
    [mainWin showFront];
    [self sendString:send toWindow:mainWin];
}
// Show the main window. If we still have it (you closed the Porthole window but it's
// alive client-side), just bring it front. If the app destroyed it (as 1Password's own tray
// toggle-hide does), we have nothing to show -> forward a tray left-click, which makes
// the app re-create/show its window (that toggle is what closed it).
- (void)menuOpenMain:(id)s {
    (void)s;
    [self activateForAppWindow];
    if (_mainWid && _windows[@(_mainWid)]) { [_windows[@(_mainWid)] showFront]; return; }
    NSNumber *twid = [[_trays allKeys] firstObject];
    if (twid) { long t = [twid longValue]; rds_button(_session, t, 1, 1, 0, 0); rds_button(_session, t, 1, 0, 0, 0); }
}
- (void)menuTrayItem:(NSMenuItem *)sender {
    NSUInteger i = [[sender representedObject] unsignedIntegerValue];
    if (i >= _trayItems.count) return;
    PortholeTrayMenuItem *it = _trayItems[i];
    if (it.popup) [self summonPopupWithSend:it.send];
    else [self focusMainThenSend:it.send];
}
- (void)menuQuit:(id)s        { (void)s; [NSApp terminate:nil]; }
// Build an NSImage from a full-frame draw (jpeg/png data, or raw 3/4-byte BGR(X)).
- (NSImage *)imageFromCoding:(NSString *)coding pixels:(NSData *)pixels w:(int)w h:(int)h stride:(int)stride {
    if (w <= 0 || h <= 0 || pixels.length == 0) return nil;
    if ([coding hasPrefix:@"jpeg"] || [coding hasPrefix:@"png"])
        return [[[NSImage alloc] initWithData:pixels] autorelease];
    BOOL is24 = !(stride >= w * 4);       // 4-byte BGRX/BGRA if stride covers it, else 3-byte BGR
    int bpp = is24 ? 3 : 4;
    if ((NSUInteger)(stride * h) > pixels.length) return nil;
    NSBitmapImageRep *rep = [[[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL
        pixelsWide:w pixelsHigh:h bitsPerSample:8 samplesPerPixel:4 hasAlpha:YES isPlanar:NO
        colorSpaceName:NSCalibratedRGBColorSpace bytesPerRow:w * 4 bitsPerPixel:32] autorelease];
    const uint8_t *s = pixels.bytes; uint8_t *d = [rep bitmapData];
    for (int y = 0; y < h; y++) {
        const uint8_t *sr = s + y * stride; uint8_t *dr = d + y * w * 4;
        for (int x = 0; x < w; x++) {     // BGR(X) -> RGBA
            dr[x*4+0] = sr[x*bpp+2]; dr[x*4+1] = sr[x*bpp+1];
            dr[x*4+2] = sr[x*bpp+0]; dr[x*4+3] = (bpp == 4) ? sr[x*bpp+3] : 255;
        }
    }
    NSImage *img = [[[NSImage alloc] initWithSize:NSMakeSize(w, h)] autorelease];
    [img addRepresentation:rep];
    return img;
}

// Stay alive as a menu-bar-resident app while a forwarded tray icon exists (so
// closing the 1Password window leaves its menu-bar item, like real macOS); with no
// tray, quit when the last window closes as before. (Cmd-Q always quits.)
- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)s {
    (void)s; return PortholeQuitsWhenWindowsClose(_appShownSomething, _trays.count);
}
// Re-launching (`op gui` / clicking the app) while we sit resident in the menu bar
// with no window open: single-instance means LaunchServices re-activates us rather
// than starting a second process -- so bring the app's main window back.
// During an install's prepare, it's this process the click re-activates (same bundle, already
// running): remember, and launch once the build is done.
- (BOOL)applicationShouldHandleReopen:(NSApplication *)app hasVisibleWindows:(BOOL)hasVisible {
    (void)app; (void)hasVisible;
    if (_preparing) { _openAfterPrepare = YES; return NO; }
    // Reuse the tray's "Open" path rather than a bare `if (_mainWid) showFront`: that
    // did nothing when 1Password had destroyed its own main window (its tray toggle-hide
    // clears _mainWid), so a Dock click / `op gui` / `open` re-activated us with NO window.
    // menuOpenMain re-shows a client-side-closed window when we still have it, and forwards
    // a tray click to make 1Password re-create the window when we don't.
    [self menuOpenMain:nil];
    return YES;
}
// A visible titled window = a real app window (main/dialog); borderless popups and the
// status-bar item don't count.
- (BOOL)hasVisibleAppWindow {
    for (NSWindow *w in [NSApp windows])
        if ([w isVisible] && ([w styleMask] & NSTitledWindowMask)) return YES;
    return NO;
}
// Dock icon while a window is shown; none while we sit menu-bar-only (a tray is keeping us
// alive with no window). Regaining Regular needs a re-activate for the icon to attach.
- (void)badgeMonitor:(PortholeBadgeMonitor *)monitor countChanged:(NSNumber *)count {
    (void)monitor;
    [count retain]; [_badgeCount release]; _badgeCount = count;
    [[NSApp dockTile] setBadgeLabel:PortholeDockBadgeLabel(count)];
    [self syncDockPresence];
}
- (void)syncDockPresence {
    BOOL hasWindow = [self hasVisibleAppWindow];
    NSApplicationActivationPolicy want =
        PortholeWantsDockIcon(hasWindow, _trays.count, [_badgeCount longLongValue] > 0)
            ? NSApplicationActivationPolicyRegular
            : NSApplicationActivationPolicyAccessory;
    if ([NSApp activationPolicy] == want) return;
    if (want == NSApplicationActivationPolicyRegular && [NSApp isActive] && hasWindow)
        [self activateForAppWindow];
    else [NSApp setActivationPolicy:want];
}
// Window notifications fire mid-transition (a closing window still reports visible), so
// re-evaluate on the next runloop turn.
- (void)scheduleDockSync:(NSNotification *)n {
    (void)n;
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(syncDockPresence) object:nil];
    [self performSelector:@selector(syncDockPresence) withObject:nil afterDelay:0 inModes:@[NSRunLoopCommonModes]];
}
static NSString * const PortholeMicrophoneForwardingKey = @"PortholeMicrophoneForwarding";
static NSString * const PortholeDeviceSaltKey = @"PortholeDeviceSalt";

static BOOL PortholeCaptureForwardingEnabled(NSUserDefaults *defaults, NSString *key) {
    NSNumber *preference = [defaults objectForKey:key];
    return preference ? [preference boolValue] : YES;
}

- (PortholeDeviceBridge *)newDeviceBridgeForCamera:(BOOL)camera {
    NSString *app = [self appSlug];
    NSString *name = [app stringByAppendingString:camera ? @"-camera.sock" : @"-audio.sock"];
    NSString *path = [_deviceSocketDirectory stringByAppendingPathComponent:name];
    if (!path.length) return nil;
    struct stat socketInfo;
    if (lstat(path.fileSystemRepresentation, &socketInfo) || !S_ISSOCK(socketInfo.st_mode) ||
        socketInfo.st_uid != getuid() || (socketInfo.st_mode & 0077)) return nil;
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSData *salt = [defaults dataForKey:PortholeDeviceSaltKey];
    if (salt.length != 32) {
        uint8_t random[32];
        arc4random_buf(random, sizeof(random));
        salt = [NSData dataWithBytes:random length:sizeof(random)];
        [defaults setObject:salt forKey:PortholeDeviceSaltKey];
    }
    return [[PortholeDeviceBridge alloc] initWithSocketPath:path app:app salt:salt camera:camera];
}

- (void)refreshDeviceBridge {
    if (_deviceBridgeSleeping || _sessionEnded) return;
    if (!_deviceBridge) _deviceBridge = [self newDeviceBridgeForCamera:NO];
    if (!_cameraBridge) _cameraBridge = [self newDeviceBridgeForCamera:YES];
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    _deviceBridge.captureAllowed = PortholeCaptureForwardingEnabled(defaults, PortholeMicrophoneForwardingKey);
    if (_deviceBridge && !_deviceBridge.running) [_deviceBridge start];

    _cameraBridge.captureAllowed = YES;
    if (_cameraBridge && !_cameraBridge.running) [_cameraBridge start];
}

- (void)audioDevicesWillSleep:(NSNotification *)notification {
    _deviceBridgeSleeping = YES;
    [_deviceBridge stop];
    [_cameraBridge stop];
}

- (void)audioDevicesDidWake:(NSNotification *)notification {
    _deviceBridgeSleeping = NO;
    [self refreshDeviceBridge];
}

- (void)refreshSoundOutput {
    NSString *uid = [PortholeDeviceInventory defaultAudioDeviceUIDForKind:PortholeDeviceOutput];
    [_audio setOutputDeviceUID:uid available:uid != nil];
}

- (void)refreshSoundOutput:(NSTimer *)timer {
    (void)timer;
    [self refreshSoundOutput];
    [self refreshDeviceBridge];
}

// Forwarded app audio (mp3 chunk, or nil = stream stopped) -> the player.
- (void)audioOut:(NSData *)mp3 { if (mp3) [_audio playChunk:mp3]; else [_audio reset]; }
// The backend lost its connection to the remote (server/container/VM gone, or the
// socket bridge dropped). There's no reconnect, so terminate cleanly rather than
// linger as a menu-bar zombie around a dead session -- a fresh `op gui` reconnects.
- (void)sessionDisconnected {
    if (_sessionEnded) return;
    _sessionEnded = YES;
    [_deviceBridge stop];
    [_cameraBridge stop];
    [_outputRouteTimer invalidate];
    [_remoteMenu stop];
    [_fileDialogs stop]; [_nativeUI cancelAll]; [_printSetup invalidate];
    [_hostScreenState stop]; [_notifications stop]; [_badgeMonitor stop];
    NSLog(@"Porthole: session disconnected; terminating");
    // Signal the launcher's watcher that this exit is a lost backend, not a user Quit.
    if (_notificationNavigation.target) {
        // A consumed alert's target must survive the fresh process. Suppress the
        // plain watcher relaunch so exactly one restart carries the latest intent.
        PortholeRunDetached([self restartCommand]);
    } else if (_lostMarker) [[NSData data] writeToFile:_lostMarker atomically:YES];
    [_notificationNavigation stop];
    if (!_replyRecoveryWindows.count) [NSApp terminate:nil];
}
- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)application {
    (void)application;
    [_notifications recoverPendingReplies];
    // Closing a recovery window is the user's explicit decision to release its
    // copyable text. Quit must not bypass that while a reply is unconfirmed.
    return _replyRecoveryWindows.count ? NSTerminateCancel : NSTerminateNow;
}
- (void)applicationWillTerminate:(NSNotification *)notification {
    (void)notification; [_deviceBridge stop]; [_cameraBridge stop]; [_outputRouteTimer invalidate]; [_fileDialogs stop]; [_nativeUI cancelAll]; [_printSetup invalidate]; [_hostScreenState stop]; [_notifications stop]; [_badgeMonitor stop]; [_notificationNavigation stop];
}
- (void)dealloc {
    _fileDialogs.delegate=nil; [_fileDialogs stop]; [_fileDialogs release];
    [_nativeUI cancelAll]; [_printSetup invalidate]; [_nativeUI release]; [_printSetup release];
    [_hostScreenState stop]; [_hostScreenState release];
    [_notifications stop];
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    [[NSDistributedNotificationCenter defaultCenter] removeObserver:self];
    [_trayArt release];
    [NSObject cancelPreviousPerformRequestsWithTarget:self];
    [[[NSWorkspace sharedWorkspace] notificationCenter] removeObserver:self];
    [_deviceBridge stop]; [_deviceBridge release];
    [_cameraBridge stop]; [_cameraBridge release];
    [_deviceSocketDirectory release];
    [_outputRouteTimer invalidate]; [_outputRouteTimer release];
    [_audio release];
    for (PortholeReplyRecovery *recovery in _replyRecoveryWindows) recovery.delegate = nil;
    [_replyRecoveryWindows release];
    [_notifications release];
    [_notificationNavigation stop]; [_notificationNavigation release];
    [_badgeMonitor stop]; [_badgeMonitor release]; [_badgeCount release];
    for (NSUInteger i = 0; _globalHotkeyRefs && i < _globalHotkeys.count; i++)
        if (_globalHotkeyRefs[i]) UnregisterEventHotKey(_globalHotkeyRefs[i]);
    free(_globalHotkeyRefs); _globalHotkeyRefs = NULL;
    [_globalHotkeys release]; _globalHotkeys = nil;
    [_trayItems release]; _trayItems = nil;
    [_pbTimer invalidate];
    rds_destroy(_session);
    [_windows release];   // before the copy their views read
    _accessibilityCopy.changed = nil; [_accessibilityCopy release];
    _accessibility.eventHandler = nil; [_accessibility release];
    [_hiddenMenuPopups release];
    [_titles release];
    _remoteMenu.delegate = nil; [_remoteMenu stop];
    [_menuController release];
    [_staticMenu release];
    [_remoteMenu release];
    [_lostMarker release];
    [_runningImage release];
    [super dealloc];
}
@end

int main(void) {
    // A write to a peer that went away (xpra, the menu bridge, the launcher) must fail, not kill the
    // viewer: a dead peer is a disconnect, and the disconnect path is what leaves the recovery marker.
    signal(SIGPIPE, SIG_IGN);
    @autoreleasepool {
        // A routine launch is held here, before NSApplication exists: until AppKit starts, LaunchServices
        // keeps the app launching and the Dock bounces its icon, as for a native app that is slow to start
        // (measured on 10.9.5; holding inside -finishLaunching doesn't work, the run loop signals ready).
        // The hold ends when the launcher says ready or needs the app to show something, or at the time
        // limit, after which the launch window shows where it's got to.
        PortholeLaunchSession *held = nil;
        NSTimeInterval heldFor = 0;
        PortholeLaunchArgs *la = PortholeParseLaunchArgs([[NSProcessInfo processInfo] arguments]);
        NSString *screenCommand = [[[NSProcessInfo processInfo] environment] objectForKey:@"PORTHOLE_SCREEN_STATE_COMMAND"]
            ?: @"/Applications/Porthole.app/Contents/Resources/engine/bin/porthole-screen-state";
        PortholeHostScreenState *hostScreenState = PortholeStartHostScreenState(la, screenCommand, PortholeAppSlug());
        if (la.launcherPath && !la.prepare) {
            held = [[[PortholeLaunchSession alloc] initWithLauncher:la.launcherPath arguments:la.launcherArgs] autorelease];
            NSDate *t0 = [NSDate date];
            PortholeHoldEnd end = [held holdUntil:[t0 dateByAddingTimeInterval:PortholeLaunchFallbackSeconds]];
            heldFor = -[t0 timeIntervalSinceNow];
            static const char *why[] = { "ready", "needs the app", "launcher output ended", "time limit" };
            NSLog(@"Porthole: launch held %.2fs (%s)", heldFor,
                  (size_t)end < sizeof why / sizeof why[0] ? why[end] : "?");
        }
        NSApplication *app = [NSApplication sharedApplication];
        [app setActivationPolicy:NSApplicationActivationPolicyRegular];
        PortholeAppDelegate *d = [[PortholeAppDelegate alloc] initWithHeldLaunch:held held:heldFor hostScreenState:hostScreenState];
        [app setDelegate:d];
        [app run];
        [hostScreenState stop];
    }
    return 0;
}
