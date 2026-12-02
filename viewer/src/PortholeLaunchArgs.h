// PortholeLaunchArgs -- what the viewer was started to do: run a launcher (--launch), prepare an app
// ahead of its launch (--prepare: an install), or connect a socket.
#import <Foundation/Foundation.h>
@interface PortholeLaunchArgs : NSObject
@property(copy) NSString *launcherPath;
@property(copy) NSArray *launcherArgs;
@property(copy) NSString *socketPath;
@property(assign) BOOL prepare;
@property(copy) NSString *navigationRequest;
@property(copy) NSString *navigationTarget;
@end
PortholeLaunchArgs *PortholeParseLaunchArgs(NSArray *argv);
// The open-application event of a launch says whether it was a Login Item's. It is current only in
// applicationDidFinishLaunching: (AppKit handles it after applicationWillFinishLaunching:).
BOOL PortholeLaunchedAsLoginItem(NSAppleEventDescriptor *launchEvent);

// Wait for this viewer and its watcher, then reopen with a native navigation
// intent. Target text is passed as a positional argument, never shell code.
NSArray *PortholeNavigationRestartCommand(pid_t pid, NSString *bundle, NSString *request, NSString *target);
