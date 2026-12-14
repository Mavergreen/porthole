#import "PortholeHotkeyRun.h"

NSArray *PortholeHotkeyRunArguments(NSRunningApplication *front) {
    return @[@"--front-pid", [NSString stringWithFormat:@"%d", front ? (int)[front processIdentifier] : 0],
             @"--front-bundle-id", [front bundleIdentifier] ?: @""];
}

BOOL PortholeHotkeyRunnable(NSString *path) {
    if (![path isKindOfClass:[NSString class]] || ![path isAbsolutePath]) return NO;
    BOOL dir = NO;
    if (![[NSFileManager defaultManager] fileExistsAtPath:path isDirectory:&dir] || dir) return NO;
    return [[NSFileManager defaultManager] isExecutableFileAtPath:path];
}

BOOL PortholeHotkeyRun(NSString *path, NSRunningApplication *front) {
    if (!PortholeHotkeyRunnable(path)) {
        fprintf(stderr, "porthole: global hotkey program %s can't run\n", [[path description] UTF8String]);
        return NO;
    }
    NSTask *task = [[[NSTask alloc] init] autorelease];
    [task setLaunchPath:path];
    [task setArguments:PortholeHotkeyRunArguments(front)];
    [task setStandardInput:[NSFileHandle fileHandleWithNullDevice]];
    [task setStandardOutput:[NSFileHandle fileHandleWithNullDevice]];
    [task setStandardError:[NSFileHandle fileHandleWithNullDevice]];
    @try { [task launch]; }
    @catch (NSException *e) {
        fprintf(stderr, "porthole: global hotkey program %s didn't start\n", [path UTF8String]);
        return NO;
    }
    return YES;
}
