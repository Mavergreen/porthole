#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import "PortholeHostScreenState.h"
#include <assert.h>
#include <sys/stat.h>

static NSTimeInterval (*realReferenceTime)(id, SEL);
static NSTimeInterval backwardsTime(id object, SEL selector) {
    return realReferenceTime(object, selector) - 3600;
}
static void spin(double seconds) {
    double end = [NSProcessInfo processInfo].systemUptime + seconds;
    while ([NSProcessInfo processInfo].systemUptime < end)
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.005]];
}
static NSString *readLog(NSString *path) {
    return [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:NULL] ?: @"";
}
int main(int argc, char **argv) {
    @autoreleasepool {
        assert(argc == 2);
        char temp[] = "/tmp/porthole-screen-regression.XXXXXX";
        assert(mkdtemp(temp)); NSString *dir = [NSString stringWithUTF8String:temp];
        NSString *command = [dir stringByAppendingPathComponent:@"deliver"];
        NSString *log = [dir stringByAppendingPathComponent:@"events"];
        NSString *failure = [log stringByAppendingString:@".fail"];
        NSString *mode = [NSString stringWithUTF8String:argv[1]];
        NSString *script = @"#!/bin/sh\necho \"$2\" >> \"$1\"\n[ ! -f \"$1.fail\" ]\n";
        if ([mode isEqualToString:@"wake"])
            script = @"#!/bin/sh\necho \"$2\" >> \"$1\"\nif [ -f \"$1.fail\" ]; then sleep 0.1; exit 1; fi\n";
        if ([mode isEqualToString:@"clock"])
            script = @"#!/bin/sh\necho \"$2\" >> \"$1\"\nsleep 5\n";
        [script writeToFile:command atomically:YES encoding:NSUTF8StringEncoding error:NULL];
        chmod(command.fileSystemRepresentation, 0755);
        PortholeScreenStateDelivery *d = [[[PortholeScreenStateDelivery alloc]
            initWithCommand:command arguments:@[log] timeout:0.2 retryDelay:0.02] autorelease];
        if ([mode isEqualToString:@"unknown"]) {
            [d seedLocked:nil screensaver:NO]; [d sessionReady];
            [d setReason:PortholeScreenLocked active:NO]; spin(0.1);
            assert([readLog(log) isEqualToString:@"inactive\n"]);
        } else if ([mode isEqualToString:@"blocked"]) {
            [@"" writeToFile:failure atomically:YES encoding:NSUTF8StringEncoding error:NULL];
            [d seedLocked:@NO screensaver:NO]; [d sessionReady]; spin(0.15);
            assert([readLog(log) isEqualToString:@"inactive\ninactive\n"]);
            [[NSFileManager defaultManager] removeItemAtPath:failure error:NULL];
            [d setReason:PortholeScreenLocked active:YES]; spin(0.15);
            assert([readLog(log) isEqualToString:@"inactive\ninactive\ninactive\nactive\n"]);
        } else if ([mode isEqualToString:@"wake"]) {
            [@"" writeToFile:failure atomically:YES encoding:NSUTF8StringEncoding error:NULL];
            PortholeScreenSleepGate *gate = [[[PortholeScreenSleepGate alloc]
                initWithDelivery:d deadline:1 acknowledge:^(long token) { (void)token; }] autorelease];
            [d sessionReady]; [gate willSleep:1]; spin(0.17);
            assert([readLog(log) isEqualToString:@"active\nactive\n"]);
            [[NSFileManager defaultManager] removeItemAtPath:failure error:NULL];
            [gate didWake]; spin(0.25);
            assert([readLog(log) isEqualToString:@"active\nactive\nactive\ninactive\n"]);
            [gate stop];
        } else if ([mode isEqualToString:@"clock"]) {
            __block BOOL acknowledged = NO;
            PortholeScreenSleepGate *gate = [[[PortholeScreenSleepGate alloc]
                initWithDelivery:d deadline:0.1 acknowledge:^(long token) { (void)token; acknowledged = YES; }] autorelease];
            [d sessionReady]; [gate willSleep:1]; spin(0.04);
            Method method = class_getClassMethod([NSDate class], @selector(timeIntervalSinceReferenceDate));
            realReferenceTime = (void *)method_getImplementation(method);
            method_setImplementation(method, (IMP)backwardsTime);
            spin(0.3);
            method_setImplementation(method, (IMP)realReferenceTime);
            assert(acknowledged);
            assert([readLog(log) isEqualToString:@"active\nactive\n"]);
            [gate stop];
        } else assert(!"unknown regression mode");
        [d stop]; [[NSFileManager defaultManager] removeItemAtPath:dir error:NULL];
        printf("host screen regression %s: OK\n", argv[1]);
    }
}
