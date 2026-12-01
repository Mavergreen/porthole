// Exercise the actual delegate lifecycle; rename only its executable entry point.
#define main PortholeViewerEntryPoint
#include "../src/main.m"
#undef main
#include <assert.h>
#include <sys/stat.h>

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
