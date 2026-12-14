// PortholeHotkeyRun -- running the program a global hotkey names (keyboard.globalHotkeys' "run").
// The program is told the app in front at the press, never anything secret.
#import <AppKit/AppKit.h>

// --front-pid <pid> --front-bundle-id <id>; a pid of 0 and an empty id when nothing is in front.
NSArray *PortholeHotkeyRunArguments(NSRunningApplication *front);
// An absolute path to an executable regular file (never looked up on PATH).
BOOL PortholeHotkeyRunnable(NSString *path);
// Starts `path` with those arguments, its output discarded; NO (and said) if it can't run.
BOOL PortholeHotkeyRun(NSString *path, NSRunningApplication *front);
