// What a global hotkey's program is told, and which programs one may run.
#import <AppKit/AppKit.h>
#import "PortholeHotkeyRun.h"
#include <assert.h>
#include <stdio.h>
#include <unistd.h>

static void test_the_program_is_told_the_front_app(void) {
    NSRunningApplication *me = [NSRunningApplication currentApplication];
    NSArray *args = PortholeHotkeyRunArguments(me);
    NSString *pid = [NSString stringWithFormat:@"%d", (int)[me processIdentifier]];
    assert(args.count == 4);
    assert([args[0] isEqualToString:@"--front-pid"] && [args[1] isEqualToString:pid]);
    assert([args[2] isEqualToString:@"--front-bundle-id"]);
    assert([args[3] isEqualToString:[me bundleIdentifier] ?: @""]);
    assert(PortholeHotkeyRunArguments(nil).count == 4 && [PortholeHotkeyRunArguments(nil)[1] isEqualToString:@"0"]);
    printf("ok test_the_program_is_told_the_front_app\n");
}

static void test_only_an_absolute_executable_file_runs(void) {
    NSString *dir = [NSTemporaryDirectory() stringByAppendingPathComponent:
                     [NSString stringWithFormat:@"hotkey-run.%d", (int)getpid()]];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:NULL];
    NSString *plain = [dir stringByAppendingPathComponent:@"plain"];
    [@"#!/bin/sh\n" writeToFile:plain atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    assert(PortholeHotkeyRunnable(@"/bin/sh"));
    assert(!PortholeHotkeyRunnable(@"sh"));
    assert(!PortholeHotkeyRunnable(@"/no/such/program"));
    assert(!PortholeHotkeyRunnable(plain));     // not executable
    assert(!PortholeHotkeyRunnable(dir));       // a directory
    assert(!PortholeHotkeyRunnable(nil) && !PortholeHotkeyRunnable(@""));
    [[NSFileManager defaultManager] removeItemAtPath:dir error:NULL];
    printf("ok test_only_an_absolute_executable_file_runs\n");
}

int main(void) {
    @autoreleasepool {
        test_the_program_is_told_the_front_app();
        test_only_an_absolute_executable_file_runs();
        printf("test_hotkey_run: OK\n");
    }
    return 0;
}
