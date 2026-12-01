#import <Foundation/Foundation.h>
#import "PortholeHostScreenState.h"
#include <assert.h>
#include <sys/stat.h>

@interface PortholeHostScreenState (Events)
- (void)screenChanged:(NSNotification *)notification;
@end

static void spin(double seconds) {
    NSDate *end = [NSDate dateWithTimeIntervalSinceNow:seconds];
    while ([end timeIntervalSinceNow] > 0)
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
}
static NSString *contents(NSString *path) {
    return [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:NULL] ?: @"";
}
static PortholeScreenStateDelivery *delivery(NSString *script, NSString *log) {
    return [[[PortholeScreenStateDelivery alloc] initWithCommand:script arguments:@[log]
        timeout:0.15 retryDelay:0.03] autorelease];
}

int main(void) {
    @autoreleasepool {
        char temp[] = "/tmp/porthole-screen-native.XXXXXX";
        assert(mkdtemp(temp));
        NSString *dir = [NSString stringWithUTF8String:temp];
        NSString *script = [dir stringByAppendingPathComponent:@"deliver"];
        NSString *log = [dir stringByAppendingPathComponent:@"events"];
        [@"#!/bin/sh\necho \"$2\" >> \"$1\"\n" writeToFile:script atomically:YES encoding:NSUTF8StringEncoding error:NULL];
        chmod(script.fileSystemRepresentation, 0755);

        // Unknown startup does not reset X; a lock received before ready is retained.
        PortholeScreenStateDelivery *d = delivery(script, log);
        [d seedLocked:nil screensaver:NO]; [d sessionReady]; spin(0.05);
        assert([contents(log) isEqualToString:@""]);
        [d stop];
        d = delivery(script, log);
        [d setReason:PortholeScreenLocked active:YES]; spin(0.05);
        assert([contents(log) isEqualToString:@""]);
        [d sessionReady]; spin(0.08);
        assert([contents(log) isEqualToString:@"active\n"]);
        // Overlap: stopping the saver and waking must not reset a locked session.
        [d setReason:PortholeScreenSaver active:YES];
        [d setReason:PortholeScreenSleeping active:YES];
        [d setReason:PortholeScreenSaver active:NO];
        [d setReason:PortholeScreenSleeping active:NO]; spin(0.08);
        assert([contents(log) isEqualToString:@"active\n"]);
        [d setReason:PortholeScreenLocked active:NO]; spin(0.08);
        assert([contents(log) isEqualToString:@"active\ninactive\n"]);
        [d stop];

        [[NSFileManager defaultManager] removeItemAtPath:log error:NULL];
        d = delivery(script, log); [d sessionReady];
        [d setReason:PortholeScreenLocked active:YES];
        [d setReason:PortholeScreenLocked active:YES];
        [d setReason:PortholeScreenLocked active:NO]; spin(0.15);
        assert([contents(log) isEqualToString:@"active\ninactive\n"]);
        [d stop];

        // Relauch with known locked state activates, rather than resetting first.
        [[NSFileManager defaultManager] removeItemAtPath:log error:NULL];
        d = delivery(script, log); [d seedLocked:@YES screensaver:NO];
        [d sessionReady]; spin(0.08);
        assert([contents(log) isEqualToString:@"active\n"]); [d stop];

        // Failed activation is retried once, then blocks reset until wake/readiness.
        [@"#!/bin/sh\necho \"$2\" >> \"$1\"\n[ ! -f \"$1.fail\" ]\n" writeToFile:script atomically:YES encoding:NSUTF8StringEncoding error:NULL];
        [@"" writeToFile:[log stringByAppendingString:@".fail"] atomically:YES encoding:NSUTF8StringEncoding error:NULL];
        [[NSFileManager defaultManager] removeItemAtPath:log error:NULL];
        d = delivery(script, log); [d sessionReady];
        [d setReason:PortholeScreenSleeping active:YES];
        [d setReason:PortholeScreenSleeping active:NO]; spin(0.25);
        assert([contents(log) isEqualToString:@"active\nactive\n"]);
        [[NSFileManager defaultManager] removeItemAtPath:[log stringByAppendingString:@".fail"] error:NULL];
        [d sessionReady]; spin(0.15);
        assert([contents(log) isEqualToString:@"active\nactive\nactive\ninactive\n"]);
        [d stop];

        // A hung command and its descendants die; stop cancels a scheduled retry.
        [@"#!/bin/sh\necho \"$2\" >> \"$1\"\n(sleep 0.7; echo escaped >> \"$1\") &\nwait\n" writeToFile:script atomically:YES encoding:NSUTF8StringEncoding error:NULL];
        [[NSFileManager defaultManager] removeItemAtPath:log error:NULL];
        d = delivery(script, log); [d sessionReady];
        [d setReason:PortholeScreenLocked active:YES]; spin(0.17); [d stop]; spin(0.8);
        assert([contents(log) isEqualToString:@"active\n"]);
        [d sessionReady]; [d setReason:PortholeScreenLocked active:NO]; spin(0.1);
        assert([contents(log) isEqualToString:@"active\n"]);

        // Power acknowledgement waits for delivery, expires, and occurs once on stop.
        [@"#!/bin/sh\necho \"$2\" >> \"$1\"\n" writeToFile:script atomically:YES encoding:NSUTF8StringEncoding error:NULL];
        d = delivery(script, log); [d sessionReady];
        NSMutableArray *ack = [NSMutableArray array];
        PortholeScreenSleepGate *gate = [[[PortholeScreenSleepGate alloc]
            initWithDelivery:d deadline:0.1 acknowledge:^(long token) { [ack addObject:@(token)]; }] autorelease];
        [gate willSleep:11]; assert(ack.count == 0); spin(0.08);
        assert([ack isEqualToArray:@[@11]]);
        [gate stop]; spin(0.05); assert(ack.count == 1); [d stop];

        d = delivery(script, log); // not ready: acknowledgement must meet deadline anyway
        gate = [[[PortholeScreenSleepGate alloc] initWithDelivery:d deadline:0.06
            acknowledge:^(long token) { [ack addObject:@(token)]; }] autorelease];
        [gate willSleep:12]; spin(0.1); assert([ack isEqualToArray:(@[@11, @12])]);
        [gate didWake]; [d sessionReady]; spin(0.1);
        assert(![d activationPending]);
        [gate willSleep:13]; [gate stop]; spin(0.12);
        assert([ack isEqualToArray:(@[@11, @12, @13])]); [d stop];

        // Native observer maps events without posting real system-wide lock notices.
        [[NSFileManager defaultManager] removeItemAtPath:log error:NULL];
        PortholeHostScreenState *host = [[[PortholeHostScreenState alloc]
            initWithCommand:script slug:log] autorelease];
        [host start];
        [host screenChanged:[NSNotification notificationWithName:@"com.apple.screenIsLocked" object:nil]];
        [host sessionReady]; spin(0.12);
        assert([contents(log) hasSuffix:@"active\n"]);
        [host screenChanged:[NSNotification notificationWithName:@"com.apple.screensaver.didstart" object:nil]];
        [host screenChanged:[NSNotification notificationWithName:@"com.apple.screenIsUnlocked" object:nil]];
        NSString *before = [[contents(log) copy] autorelease]; spin(0.08);
        assert([contents(log) isEqualToString:before]);
        [host screenChanged:[NSNotification notificationWithName:@"com.apple.screensaver.didstop" object:nil]];
        spin(0.08); assert([contents(log) hasSuffix:@"inactive\n"]);
        [host stop]; before = [[contents(log) copy] autorelease];
        [host screenChanged:[NSNotification notificationWithName:@"com.apple.screenIsLocked" object:nil]];
        [host sessionReady]; spin(0.08); assert([contents(log) isEqualToString:before]);
        [[NSFileManager defaultManager] removeItemAtPath:dir error:NULL];
        puts("test_host_screen_state: OK");
    }
}
