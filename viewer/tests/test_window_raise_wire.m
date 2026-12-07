#import <Foundation/Foundation.h>
#import "PortholeClient.h"
#import "PortholeProtocol.h"
#include <assert.h>

@interface RaiseClient : PortholeClient
@end
@implementation RaiseClient
- (void)sendPacket:(NSArray *)packet {}
@end

static long raised;
static NSUInteger count;
static long popupParent;
static long gotXid;
static void newWindow(void *ctx, long wid, int x, int y, int w, int h,
                      int overrideRedirect, const char *title, long menuPopupParent, long xid) {
    popupParent = menuPopupParent;
    gotXid = xid;
}
static void raiseWindow(void *ctx, long wid) { raised = wid; count++; }

static void receive(RaiseClient *client, NSArray *packet) {
    [client transport:nil didReceivePayload:[PortholeProtocol encodeValue:packet] rawChunks:@{}];
}

int main(void) {
    @autoreleasepool {
        rds_callbacks callbacks = {0};
        callbacks.window_raise = raiseWindow;
        callbacks.new_window = newWindow;
        RaiseClient *client = [[[RaiseClient alloc] initWithSocketPath:@"/unused" callbacks:&callbacks] autorelease];
        receive(client, @[@"new-window", @17, @0, @0, @640, @480]);
        assert(gotXid == 0);
        receive(client, @[@"new-window", @23, @0, @0, @20, @20, @{@"xid": @"0x1e00007"}]);
        assert(gotXid == 0x1e00007);
        receive(client, @[@"raise-window", @17]);
        assert(raised == 17 && count == 1);
        receive(client, @[@"window-raise", @17]);
        assert(raised == 17 && count == 2);
        receive(client, @[@"new-override-redirect", @18, @0, @0, @20, @20]);
        assert(popupParent == 0);
        NSDictionary *menu = @{@"window-type": @[@"POPUP_MENU"], @"transient-for": @17};
        receive(client, @[@"new-override-redirect", @19, @0, @0, @20, @20, menu]);
        assert(popupParent == 17);
        receive(client, @[@"new-window", @20, @0, @0, @20, @20, menu]);
        assert(popupParent == 0);
        receive(client, @[@"new-override-redirect", @21, @0, @0, @20, @20,
                           @{@"window-type": @[@"TOOLTIP"], @"transient-for": @17}]);
        assert(popupParent == 0);
        receive(client, @[@"new-override-redirect", @22, @0, @0, @20, @20,
                           @{@"window-type": @[@"POPUP_MENU"], @"transient-for": @[] }]);
        assert(popupParent == 0);
        receive(client, @[@"raise-window", @18]);
        receive(client, @[@"raise-window", @{}]);
        receive(client, @[@"raise-window", @0]);
        receive(client, @[@"raise-window"]);
        assert(count == 2);
    }
    return 0;
}
