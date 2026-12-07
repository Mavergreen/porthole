// A window the remote app removes must leave the screen at once, not when it is freed.
// Its last release can wait in an autorelease pool that AppKit drains only after the next
// input event, so a prompt 1Password had already dismissed stayed up until the mouse moved.
#import <Cocoa/Cocoa.h>
#import "PortholeWindow.h"
#include <assert.h>

int main(void) {
    [NSApplication sharedApplication];
    @autoreleasepool {   // stands for one pass of the run loop that has not drained yet
        PortholeWindow *w = [[PortholeWindow alloc] initWithSession:NULL wid:7
                                                              frame:NSMakeRect(100, 100, 200, 100)
                                                   overrideRedirect:NO parentTopLeft:NSZeroPoint
                                                              title:@"prompt" xid:0x1e00007];
        assert(w.xid == 0x1e00007);
        assert(w.nativeWindow != nil);    // native sheets attach to the managed window
        assert(w.nativeWindow.delegate == w);
        [w showFront];
        assert([w isOnScreen]);
        [[w retain] autorelease];   // some reference still pending in the open pool
        [w remove];                 // what the shell does on lost-window
        [w release];
        assert(![w isOnScreen]);    // gone now, though the pool still holds it
    }
    printf("test_window_teardown: OK\n");
    return 0;
}
