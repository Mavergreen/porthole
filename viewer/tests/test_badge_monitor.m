#import <Foundation/Foundation.h>
#import "PortholeBadgeMonitor.h"
#import <signal.h>
#import <errno.h>

@interface BadgeDelegate : NSObject <PortholeBadgeMonitorDelegate>
@property(retain) NSMutableArray *values;
@end
@implementation BadgeDelegate
@synthesize values;
- (id)init { if ((self = [super init])) values = [[NSMutableArray alloc] init]; return self; }
- (void)badgeMonitor:(PortholeBadgeMonitor *)monitor countChanged:(NSNumber *)count {
    if (![NSThread isMainThread]) abort();
    [values addObject:count ?: (id)[NSNull null]];
}
- (void)dealloc { [values release]; [super dealloc]; }
@end

#define CHECK(c, m) do { if (!(c)) { fprintf(stderr, "FAIL: %s (line %d)\n", m, __LINE__); return 1; } } while (0)
static void pump(double seconds) {
    NSDate *until = [NSDate dateWithTimeIntervalSinceNow:seconds];
    while ([until timeIntervalSinceNow] > 0)
        [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:.01]];
}
static NSString *fixture(NSString *directory, NSString *name, NSString *script) {
    NSString *path = [directory stringByAppendingPathComponent:name];
    [script writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    return path;
}
static PortholeBadgeMonitor *monitor(NSString *script, BadgeDelegate *delegate) {
    PortholeBadgeMonitor *m = [[PortholeBadgeMonitor alloc] initWithCommand:@"/bin/sh" arguments:@[script]];
    m.delegate = delegate;
    [m start];
    return m;
}

int main(void) {
    @autoreleasepool {
        CHECK(PortholeDockBadgeLabel(nil) == nil, "unknown has no badge");
        CHECK(PortholeDockBadgeLabel(@0) == nil, "zero has no badge");
        CHECK([PortholeDockBadgeLabel(@1) isEqualToString:@"1"], "small count exact");
        CHECK([PortholeDockBadgeLabel(@999) isEqualToString:@"999"], "999 exact");
        CHECK([PortholeDockBadgeLabel(@1000) isEqualToString:@"999+"], "large count capped for display");
        CHECK([PortholeDockBadgeLabel(@9223372036854775807LL) isEqualToString:@"999+"], "int64 max capped safely");
        NSString *directory = [NSTemporaryDirectory() stringByAppendingPathComponent:[[NSProcessInfo processInfo] globallyUniqueString]];
        [[NSFileManager defaultManager] createDirectoryAtPath:directory withIntermediateDirectories:YES attributes:nil error:NULL];
        NSString *script = fixture(directory, @"stream.sh", @"printf '{\"known\":true,\"count\":'; sleep .05\nprintf '12,\"visible\":true}\\n'\nprintf '%s\\n' '{\"known\":true,\"count\":12,\"visible\":true}' '{\"known\":true,\"count\":12,\"visible\":false}' '{\"known\":false,\"count\":0,\"visible\":false}' '{\"known\":true,\"count\":9223372036854775807,\"visible\":true}'\nread keepalive\n");
        BadgeDelegate *delegate = [[BadgeDelegate alloc] init];
        PortholeBadgeMonitor *m = monitor(script, delegate);
        pump(.4);
        CHECK(([delegate.values isEqualToArray:@[[NSNull null], @12, @0, [NSNull null], @9223372036854775807LL]]), "fragments, dedup, hidden, unknown and int64 retained");
        [m stop]; [m release]; [delegate release];

        script = fixture(directory, @"invalid.sh", @"printf '%s\\n' '{\"known\":true,\"count\":5,\"visible\":true}' 'junk' '[]' '{\"known\":1,\"count\":1,\"visible\":true}' '{\"known\":true,\"count\":true,\"visible\":true}' '{\"known\":true,\"count\":-1,\"visible\":true}' '{\"known\":true,\"count\":1.5,\"visible\":true}' '{\"known\":true,\"count\":9223372036854775808,\"visible\":true}' '{\"known\":true,\"count\":1,\"visible\":1}' '{\"known\":true,\"visible\":true}'\n# Overlong line followed by valid state must recover without accepting its tail.\ni=0; while [ $i -lt 10000 ]; do printf x; i=$((i+1)); done\nprintf '%s\\n' '{\"known\":true,\"count\":98,\"visible\":true}' '{\"known\":true,\"count\":7,\"visible\":true}'\nread keepalive\n");
        delegate = [[BadgeDelegate alloc] init]; m = monitor(script, delegate); pump(.6);
        CHECK(([delegate.values isEqualToArray:@[[NSNull null], @5, @7]]), "invalid and oversized lines rejected and next valid line recovered");
        [m stop]; [m release]; [delegate release];

        NSString *attempts = [directory stringByAppendingPathComponent:@"attempts"];
        script = fixture(directory, @"restart.sh", [NSString stringWithFormat:@"echo launch >> '%@'\nprintf '%%s\\n' '{\"known\":true,\"count\":3,\"visible\":true}'\n", attempts]);
        delegate = [[BadgeDelegate alloc] init]; m = monitor(script, delegate); pump(1.5);
        NSString *launched = [NSString stringWithContentsOfFile:attempts encoding:NSUTF8StringEncoding error:NULL];
        CHECK([[launched componentsSeparatedByString:@"launch"] count] == 3, "one bounded reconnect occurs after exit");
        CHECK([delegate.values containsObject:@3] && [[delegate.values lastObject] isEqual:[NSNull null]], "disconnect clears previous unread state");
        [m stop]; [m release]; NSUInteger updates = delegate.values.count; pump(1.1);
        CHECK(delegate.values.count == updates, "stop cancels reconnect and callbacks");
        CHECK([[NSString stringWithContentsOfFile:attempts encoding:NSUTF8StringEncoding error:NULL] isEqual:launched], "release leaves no reconnect timer");
        [delegate release];

        NSString *pidfile = [directory stringByAppendingPathComponent:@"pid"];
        NSString *eof = [directory stringByAppendingPathComponent:@"eof"];
        script = fixture(directory, @"stop.sh", [NSString stringWithFormat:@"echo $$ > '%@'\nread keepalive\necho eof > '%@'\n", pidfile, eof]);
        delegate = [[BadgeDelegate alloc] init]; m = monitor(script, delegate); pump(.2);
        CHECK(![[NSFileManager defaultManager] fileExistsAtPath:eof], "stdin kept open while monitor is active");
        pid_t pid = [[NSString stringWithContentsOfFile:pidfile encoding:NSUTF8StringEncoding error:NULL] intValue];
        CHECK(pid > 0, "child PID recorded");
        [m stop]; [m release]; pump(.5);
        CHECK([[NSFileManager defaultManager] fileExistsAtPath:eof], "stop closes stdin before terminating child");
        CHECK(kill(pid, 0) == -1 && errno == ESRCH, "stopped child is reaped");
        [delegate release];

        // Releasing an active monitor must close stdin without requiring stop.
        [[NSFileManager defaultManager] removeItemAtPath:eof error:NULL];
        delegate = [[BadgeDelegate alloc] init]; m = monitor(script, delegate); pump(.2);
        pid = [[NSString stringWithContentsOfFile:pidfile encoding:NSUTF8StringEncoding error:NULL] intValue];
        [m release]; updates = delegate.values.count; pump(.5);
        CHECK([[NSFileManager defaultManager] fileExistsAtPath:eof], "release closes live child stdin");
        CHECK(kill(pid, 0) == -1 && errno == ESRCH, "release reaps live child");
        CHECK(delegate.values.count == updates, "release leaves no observer callback");
        [delegate release];

        // A reconnect timer cannot retain the monitor after the child exits.
        script = fixture(directory, @"release-retry.sh", [NSString stringWithFormat:@"echo launch >> '%@'\n", attempts]);
        [[NSFileManager defaultManager] removeItemAtPath:attempts error:NULL];
        delegate = [[BadgeDelegate alloc] init]; m = monitor(script, delegate); pump(.2);
        launched = [NSString stringWithContentsOfFile:attempts encoding:NSUTF8StringEncoding error:NULL];
        CHECK([launched isEqualToString:@"launch\n"], "retry release fixture launched once");
        [m release]; updates = delegate.values.count; pump(1.1);
        CHECK([[NSString stringWithContentsOfFile:attempts encoding:NSUTF8StringEncoding error:NULL] isEqual:launched], "release cancels pending reconnect without stop");
        CHECK(delegate.values.count == updates, "released retry owner cannot receive callbacks");
        [delegate release];
        [[NSFileManager defaultManager] removeItemAtPath:directory error:NULL];
        puts("PASS: badge stream validation, reconnect and process lifecycle");
    }
    return 0;
}
