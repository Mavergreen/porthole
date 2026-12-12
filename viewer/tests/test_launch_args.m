#import <Foundation/Foundation.h>
#import "PortholeLaunchArgs.h"
#include <assert.h>
#include <sys/stat.h>

int main(void) {
    @autoreleasepool {
        PortholeLaunchArgs *a = PortholeParseLaunchArgs(@[@"/x/Porthole", @"--launch", @"/x/bin/sig", @"--rebuild"]);
        assert([a.launcherPath isEqualToString:@"/x/bin/sig"]);
        assert([a.launcherArgs isEqualToArray:@[@"--rebuild"]]);
        assert(a.socketPath == nil);   // the launcher path is not the socket

        PortholeLaunchArgs *b = PortholeParseLaunchArgs(@[@"/x/Porthole", @"/tmp/app-xpra.sock", @"-psn_0_123"]);
        assert(b.launcherPath == nil);
        assert([b.socketPath isEqualToString:@"/tmp/app-xpra.sock"]);

        assert(!a.prepare);

        // An install's prepare: the launcher runs with --prepare first, then whatever followed.
        PortholeLaunchArgs *p = PortholeParseLaunchArgs(@[@"/x/Porthole", @"--prepare", @"/x/bin/sig", @"-v"]);
        assert(p.prepare);
        assert([p.launcherPath isEqualToString:@"/x/bin/sig"]);
        assert([p.launcherArgs isEqualToArray:(@[@"--prepare", @"-v"])]);
        assert(p.socketPath == nil);

        PortholeLaunchArgs *c = PortholeParseLaunchArgs(@[@"/x/Porthole"]);
        assert(c.launcherPath == nil && c.socketPath == nil);
        // A Login Item launch says so in its open-application event; any other launch doesn't.
        NSAppleEventDescriptor *oapp = [NSAppleEventDescriptor appleEventWithEventClass:kCoreEventClass
            eventID:kAEOpenApplication targetDescriptor:nil returnID:kAutoGenerateReturnID transactionID:kAnyTransactionID];
        assert(!PortholeLaunchedAsLoginItem(oapp));
        [oapp setParamDescriptor:[NSAppleEventDescriptor descriptorWithEnumCode:keyAELaunchedAsLogInItem] forKeyword:keyAEPropData];
        assert(PortholeLaunchedAsLoginItem(oapp));
        assert(!PortholeLaunchedAsLoginItem(nil));
        NSAppleEventDescriptor *odoc = [NSAppleEventDescriptor appleEventWithEventClass:kCoreEventClass
            eventID:kAEOpenDocuments targetDescriptor:nil returnID:kAutoGenerateReturnID transactionID:kAnyTransactionID];
        [odoc setParamDescriptor:[NSAppleEventDescriptor descriptorWithEnumCode:keyAELaunchedAsLogInItem] forKeyword:keyAEPropData];
        assert(!PortholeLaunchedAsLoginItem(odoc));
        NSString *request = @"abcdef0123456789abcdef0123456789";
        NSString *target = @"{\"v\":1,\"opaque\":\"target with spaces\"}";
        PortholeLaunchArgs *navigation = PortholeParseLaunchArgs(@[@"viewer", @"--launch", @"/x/bin/app",
            @"--notification-navigation", request, target, @"--rebuild"]);
        assert([navigation.launcherArgs isEqual:(@[@"--rebuild"])]);
        assert([navigation.navigationRequest isEqual:request] && [navigation.navigationTarget isEqual:target]);
        navigation = PortholeParseLaunchArgs(@[@"viewer", @"--notification-navigation", request, target,
            @"--prepare", @"/launcher", @"--rebuild"]);
        assert(navigation.prepare && [navigation.navigationTarget isEqual:target]);
        assert([navigation.launcherArgs isEqual:(@[@"--prepare", @"--rebuild"])]);
        navigation = PortholeParseLaunchArgs(@[@"viewer", @"--launch", @"/launcher", @"--notification-navigation", @"bad", target]);
        assert(navigation.navigationTarget == nil && navigation.launcherArgs.count == 0);
        assert(PortholeNavigationRestartCommand(123, @"/Applications/App.app", @"bad", target) == nil);

        // Execute the real restart command against the OS process boundary,
        // replacing only open/pgrep. Targets containing shell syntax stay data.
        NSString *temporary = [NSTemporaryDirectory() stringByAppendingPathComponent:[[NSUUID UUID] UUIDString]];
        [[NSFileManager defaultManager] createDirectoryAtPath:temporary withIntermediateDirectories:YES attributes:nil error:NULL];
        NSString *openPath = [temporary stringByAppendingPathComponent:@"open"];
        NSString *pgrepPath = [temporary stringByAppendingPathComponent:@"pgrep"];
        NSString *capturePath = [temporary stringByAppendingPathComponent:@"args"];
        NSString *markerPath = [temporary stringByAppendingPathComponent:@"must-not-exist"];
        [@"#!/bin/sh\nprintf '%s\\000' \"$@\" > \"$NAV_CAPTURE\"\n" writeToFile:openPath atomically:YES encoding:NSUTF8StringEncoding error:NULL];
        [@"#!/bin/sh\nexit 1\n" writeToFile:pgrepPath atomically:YES encoding:NSUTF8StringEncoding error:NULL];
        chmod(openPath.fileSystemRepresentation, 0755); chmod(pgrepPath.fileSystemRepresentation, 0755);
        NSString *shellTarget = [NSString stringWithFormat:@"opaque ' $HOME `id` $(touch %@) \" target", markerPath];
        NSString *bundle = @"/Applications/Linux Demo.app";
        NSArray *command = PortholeNavigationRestartCommand(123456789, bundle, request, shellTarget);
        NSTask *restart = [[[NSTask alloc] init] autorelease];
        restart.launchPath = command[0];
        restart.arguments = [command subarrayWithRange:NSMakeRange(1, command.count - 1)];
        restart.environment = @{@"PATH": [temporary stringByAppendingString:@":/usr/bin:/bin"], @"NAV_CAPTURE": capturePath};
        [restart launch]; [restart waitUntilExit];
        assert(restart.terminationStatus == 0);
        NSString *capturedArgs = [NSString stringWithContentsOfFile:capturePath encoding:NSUTF8StringEncoding error:NULL];
        NSString *separator = [NSString stringWithFormat:@"%C", (unichar)0];
        assert([[capturedArgs componentsSeparatedByString:separator] isEqual:(@[bundle, @"--args", @"--notification-navigation", request, shellTarget, @""])]);
        assert(![[NSFileManager defaultManager] fileExistsAtPath:markerPath]);
        [[NSFileManager defaultManager] removeItemAtPath:temporary error:NULL];

        // PORTHOLE_A11Y_SOCK / PORTHOLE_MENU_SOCK overrides for throwaway check instances.
        assert([PortholeAccessibilitySocketPath(@"demo", @{})
            isEqualToString:[NSTemporaryDirectory() stringByAppendingPathComponent:@"demo-a11y.sock"]]);
        assert([PortholeAccessibilitySocketPath(@"demo", @{@"PORTHOLE_A11Y_SOCK": @""})
            isEqualToString:[NSTemporaryDirectory() stringByAppendingPathComponent:@"demo-a11y.sock"]]);
        assert([PortholeAccessibilitySocketPath(@"demo", @{@"PORTHOLE_A11Y_SOCK": @"/tmp/demo-check-a11y.sock"})
            isEqualToString:@"/tmp/demo-check-a11y.sock"]);
        assert([PortholeMenuSocketPath(@"demo", @{})
            isEqualToString:[NSTemporaryDirectory() stringByAppendingPathComponent:@"demo-menu.sock"]]);
        assert([PortholeMenuSocketPath(@"demo", @{@"PORTHOLE_MENU_SOCK": @"/tmp/demo-check-menu.sock"})
            isEqualToString:@"/tmp/demo-check-menu.sock"]);
        printf("test_launch_args: OK\n");
    }
    return 0;
}
