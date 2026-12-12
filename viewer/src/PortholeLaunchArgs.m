#import "PortholeLaunchArgs.h"
#import "PortholeNotificationNavigation.h"
@implementation PortholeLaunchArgs
@synthesize launcherPath, launcherArgs, socketPath, prepare, navigationRequest, navigationTarget;
- (void)dealloc { [launcherPath release]; [launcherArgs release]; [socketPath release]; [navigationRequest release]; [navigationTarget release]; [super dealloc]; }
@end

PortholeLaunchArgs *PortholeParseLaunchArgs(NSArray *argv) {
    PortholeLaunchArgs *r = [[[PortholeLaunchArgs alloc] init] autorelease];
    // The bundle stub adds --launch before LaunchServices' --args. Extract
    // native intent flags throughout argv before splitting off shell arguments.
    NSMutableArray *clean = [NSMutableArray array];
    for (NSUInteger i = 0; i < argv.count; i++) {
        if ([argv[i] isEqual:@"--notification-navigation"]) {
            if (i + 2 < argv.count && PortholeReplyTokenValid(argv[i+1]) && PortholeNavigationTargetValid(argv[i+2])) {
                r.navigationRequest = argv[i+1]; r.navigationTarget = argv[i+2];
            }
            i += MIN((NSUInteger)2, argv.count - i - 1);
        } else [clean addObject:argv[i]];
    }
    argv = clean;
    for (NSUInteger i = 1; i < argv.count; i++) {
        NSString *a = argv[i];
        if ([a isEqualToString:@"--launch"] && i + 1 < argv.count) {
            r.launcherPath = argv[i + 1];
            r.launcherArgs = [argv subarrayWithRange:NSMakeRange(i + 2, argv.count - i - 2)];
            break;
        }
        if ([a isEqualToString:@"--prepare"] && i + 1 < argv.count) {
            r.prepare = YES;
            r.launcherPath = argv[i + 1];
            r.launcherArgs = [@[@"--prepare"] arrayByAddingObjectsFromArray:
                [argv subarrayWithRange:NSMakeRange(i + 2, argv.count - i - 2)]];
            break;
        }
        if (!r.socketPath && [a hasPrefix:@"/"]) r.socketPath = a;   // today's `Porthole <socket>` form
    }
    return r;
}

BOOL PortholeLaunchedAsLoginItem(NSAppleEventDescriptor *e) {
    return e && [e eventClass] == kCoreEventClass && [e eventID] == kAEOpenApplication
        && [[e paramDescriptorForKeyword:keyAEPropData] enumCodeValue] == keyAELaunchedAsLogInItem;
}

NSArray *PortholeNavigationRestartCommand(pid_t pid, NSString *bundle, NSString *request, NSString *target) {
    if (!PortholeReplyTokenValid(request) || !PortholeNavigationTargetValid(target) || !bundle.length) return nil;
    NSString *watcher = [bundle stringByAppendingPathComponent:@"Contents/Resources/bin/porthole-recover-watch"];
    NSString *script =
        @"while kill -0 \"$1\" 2>/dev/null; do sleep 0.2; done; "
        @"i=0; while [ \"$i\" -lt 150 ] && pgrep -f \"$2\" >/dev/null 2>&1; do sleep 0.2; i=$((i + 1)); done; "
        @"exec open \"$3\" --args --notification-navigation \"$4\" \"$5\"";
    return @[@"/bin/sh", @"-c", script, @"sh", [NSString stringWithFormat:@"%d", (int)pid], watcher, bundle, request, target];
}

static NSString *PortholeSocketPath(NSString *slug, NSDictionary *env, NSString *overrideKey, NSString *suffix) {
    NSString *override = env[overrideKey];
    if ([override isKindOfClass:[NSString class]] && override.length) return override;
    return [NSTemporaryDirectory() stringByAppendingPathComponent:[slug stringByAppendingString:suffix]];
}

NSString *PortholeAccessibilitySocketPath(NSString *slug, NSDictionary *env) {
    return PortholeSocketPath(slug, env, @"PORTHOLE_A11Y_SOCK", @"-a11y.sock");
}

NSString *PortholeMenuSocketPath(NSString *slug, NSDictionary *env) {
    return PortholeSocketPath(slug, env, @"PORTHOLE_MENU_SOCK", @"-menu.sock");
}
