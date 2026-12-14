// Exercise the actual delegate lifecycle; rename only its executable entry point.
#define main PortholeViewerEntryPoint
#include "../src/main.m"
#undef main
#include <assert.h>
#include <sys/stat.h>

@interface MenuFixture : PortholeAppDelegate
@property(nonatomic, copy) NSString *fixtureSlug;
@property(nonatomic, copy) NSDictionary *fixtureManifest;
@end
@implementation MenuFixture
- (NSString *)appSlug { return _fixtureSlug; }
- (NSDictionary *)menuManifest { return _fixtureManifest ?: @{}; }
- (void)dealloc { [_fixtureSlug release]; [_fixtureManifest release]; [super dealloc]; }
@end

@interface ActivationFixture : NSObject
@property(nonatomic, readonly) NSApplicationActivationPolicy activationPolicy;
- (BOOL)setActivationPolicy:(NSApplicationActivationPolicy)policy;
@property(nonatomic, getter=isActive) BOOL active;
@property(nonatomic) BOOL activateSucceeds;
@property(nonatomic) NSUInteger activationRequests;
@property(nonatomic) NSUInteger fallbackRequests;
@end
@implementation ActivationFixture
- (BOOL)setActivationPolicy:(NSApplicationActivationPolicy)policy {
    _activationPolicy = policy;
    return YES;
}
- (BOOL)activateWithOptions:(NSApplicationActivationOptions)options {
    assert(_activationPolicy == NSApplicationActivationPolicyRegular);
    assert(options == NSApplicationActivateIgnoringOtherApps);
    _activationRequests++;
    return _activateSucceeds;
}
- (void)activateIgnoringOtherApps:(BOOL)flag {
    assert(_activationPolicy == NSApplicationActivationPolicyRegular);
    assert(flag);
    _fallbackRequests++;
}
@end

static void checkForegroundActivation(void) {
    ActivationFixture *f = [[[ActivationFixture alloc] init] autorelease];
    [f setActivationPolicy:NSApplicationActivationPolicyAccessory];
    f.active = YES;
    f.activateSucceeds = YES;
    PortholeActivateAppWithMenu((id)f, (id)f);
    assert(f.activationRequests == 1 && f.fallbackRequests == 0);
    PortholeActivateAppWithMenu((id)f, (id)f);
    assert(f.activationRequests == 1); // Already foreground and regular.
    f.active = NO;
    f.activateSucceeds = NO;
    PortholeActivateAppWithMenu((id)f, (id)f);
    assert(f.activationRequests == 2 && f.fallbackRequests == 1);
}

@interface OpenFixture : PortholeAppDelegate
@property(nonatomic) BOOL activationRequested;
@property(nonatomic) NSUInteger raised;
@end
@implementation OpenFixture
- (void)activateForAppWindow { _activationRequested = YES; }
- (void)showFront {
    assert(_activationRequested);
    _activationRequested = NO;
    _raised++;
}
@end

static void checkUserOpenPaths(void) {
    OpenFixture *d = [[OpenFixture alloc] initWithHeldLaunch:nil held:0 hostScreenState:nil];
    // The fake window tracks the order of events without making this test frontmost.
    NSMutableDictionary *windows = [NSMutableDictionary dictionaryWithObject:d forKey:@1];
    [d setValue:windows forKey:@"windows"];
    [d setValue:@1 forKey:@"mainWid"];
    [d menuOpenMain:nil];
    [d applicationShouldHandleReopen:NSApp hasVisibleWindows:YES];
    [d notificationNavigationDidOpen:nil];
    assert(d.raised == 3);
    [windows removeAllObjects];
    [d release];
}

static void checkAppMenus(void) {
    [NSApplication sharedApplication];
    MenuFixture *d = [[[MenuFixture alloc] initWithHeldLaunch:nil held:0 hostScreenState:nil] autorelease];
    for (NSString *slug in @[@"signal-desktop", @"1password"]) {
        d.fixtureSlug = slug;
        NSMenu *appMenu = [[d buildMainMenu] itemAtIndex:0].submenu;
        assert(![appMenu itemWithTitle:@"Notifications"]);
        assert(![appMenu itemWithTitle:@"Sound Output"]);
        assert(![appMenu itemWithTitle:@"Forward Mac Microphones"]);
        assert(![appMenu itemWithTitle:@"Forward Mac Cameras"]);
        NSMenu *tray = [d buildTrayMenu];
        assert(![tray itemWithTitle:@"Notifications"]);
        // Whatever the app, its menu-bar items come only from its manifest (none here): no slug is
        // special. Without any, the menu is Open <name> / — / Quit, as before.
        assert([tray indexOfItemWithTarget:d andAction:@selector(menuTrayItem:)] < 0);
        assert(tray.numberOfItems == 3 && [[tray itemAtIndex:1] isSeparatorItem]);
    }
    // Declared items sit between Open and Quit exactly as declared: 1Password's menu stays
    // Open / Open Quick Access / — / Lock / Settings / Quit, no separator added before Quit.
    d.fixtureManifest = @{@"trayMenu": @[
        @{@"title": @"Open Quick Access", @"send": @"ctrl+shift+space", @"popup": @YES},
        @{@"separator": @YES},
        @{@"title": @"Lock", @"send": @"ctrl+shift+l", @"enabledWhen": @"unlocked"},
        @{@"title": @"Settings", @"send": @"ctrl+comma"}]};
    NSMenu *tray = [d buildTrayMenu];
    assert(tray.numberOfItems == 6);
    assert([[tray itemAtIndex:2] isSeparatorItem] && ![[tray itemAtIndex:4] isSeparatorItem]);
    assert([[[tray itemAtIndex:5] title] isEqualToString:@"Quit"]);
}

@interface CameraBridgeFixture : PortholeDeviceBridge
@property(nonatomic) NSUInteger starts;
@end
@implementation CameraBridgeFixture
- (void)start { _starts++; }
@end

static void checkCameraForwarding(void) {
    PortholeAppDelegate *delegate = [[[PortholeAppDelegate alloc] initWithHeldLaunch:nil held:0 hostScreenState:nil] autorelease];
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    [defaults registerDefaults:@{@"PortholeCameraForwarding": @NO}];
    CameraBridgeFixture *camera = [[[CameraBridgeFixture alloc] initWithSocketPath:@"/unused" app:@"fixture" salt:nil camera:YES] autorelease];
    [delegate setValue:camera forKey:@"cameraBridge"];
    [delegate refreshDeviceBridge];
    assert(camera.captureAllowed && camera.starts == 1);
}

static void spin(void) {
    NSDate *until = [NSDate dateWithTimeIntervalSinceNow:0.15];
    while ([until timeIntervalSinceNow] > 0)
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
}
static NSString *readLog(NSString *path) {
    return [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:NULL] ?: @"";
}
int main(void) {
    @autoreleasepool {
        checkAppMenus();
        checkCameraForwarding();
        checkForegroundActivation();
        checkUserOpenPaths();
        char temp[] = "/tmp/porthole-screen-integration.XXXXXX";
        assert(mkdtemp(temp)); NSString *dir = [NSString stringWithUTF8String:temp];
        NSString *command = [dir stringByAppendingPathComponent:@"deliver"];
        NSString *log = [dir stringByAppendingPathComponent:@"events"];
        [@"#!/bin/sh\necho \"$2\" >> \"$1\"\n" writeToFile:command atomically:YES encoding:NSUTF8StringEncoding error:NULL];
        chmod(command.fileSystemRepresentation, 0755);
        PortholeLaunchArgs *prepare = PortholeParseLaunchArgs(@[@"viewer", @"--prepare", @"/bin/true"]);
        assert(PortholeStartHostScreenState(prepare, command, log) == nil);
        assert(![[NSFileManager defaultManager] fileExistsAtPath:log]);
        PortholeLaunchArgs *direct = PortholeParseLaunchArgs(@[@"viewer", @"/tmp/direct.sock"]);
        PortholeHostScreenState *host = PortholeStartHostScreenState(direct, command, log);
        assert(host);
        [host screenChanged:[NSNotification notificationWithName:@"com.apple.screenIsLocked" object:nil]];
        spin(); assert([readLog(log) isEqualToString:@""]);
        PortholeAppDelegate *delegate = [[PortholeAppDelegate alloc] initWithHeldLaunch:nil held:0 hostScreenState:host];
        [delegate appIsUp]; spin(); assert([readLog(log) hasSuffix:@"active\n"]);
        // Resident tray keeps this same delegate and observer alive.
        [delegate setValue:[NSMutableDictionary dictionaryWithObject:[NSNull null] forKey:@1] forKey:@"trays"];
        assert(![delegate applicationShouldTerminateAfterLastWindowClosed:nil]);
        [host screenChanged:[NSNotification notificationWithName:@"com.apple.screenIsUnlocked" object:nil]];
        spin(); assert([readLog(log) hasSuffix:@"inactive\n"]);
        [delegate applicationWillTerminate:nil];
        NSString *before = [[readLog(log) copy] autorelease];
        [host screenChanged:[NSNotification notificationWithName:@"com.apple.screenIsLocked" object:nil]];
        spin(); assert([readLog(log) isEqualToString:before]);
        [delegate release];
        // Backend loss cleans up the observer before any application termination.
        host = PortholeStartHostScreenState(direct, command, log);
        delegate = [[PortholeAppDelegate alloc] initWithHeldLaunch:nil held:0 hostScreenState:host];
        [delegate sessionDisconnected];
        [host screenChanged:[NSNotification notificationWithName:@"com.apple.screenIsLocked" object:nil]];
        [host sessionReady]; spin(); assert([readLog(log) isEqualToString:before]);
        [delegate release];
        [[NSFileManager defaultManager] removeItemAtPath:dir error:NULL];
        puts("test_host_screen_integration: OK");
    }
}
