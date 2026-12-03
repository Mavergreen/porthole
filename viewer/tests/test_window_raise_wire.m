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
static void raiseWindow(void *ctx, long wid) { raised = wid; count++; }

static void receive(RaiseClient *client, NSArray *packet) {
    [client transport:nil didReceivePayload:[PortholeProtocol encodeValue:packet] rawChunks:@{}];
}

int main(void) {
    @autoreleasepool {
        rds_callbacks callbacks = {0};
        callbacks.window_raise = raiseWindow;
        RaiseClient *client = [[[RaiseClient alloc] initWithSocketPath:@"/unused" callbacks:&callbacks] autorelease];
        receive(client, @[@"new-window", @17, @0, @0, @640, @480]);
        receive(client, @[@"raise-window", @17]);
        assert(raised == 17 && count == 1);
        receive(client, @[@"window-raise", @17]);
        assert(raised == 17 && count == 2);
        receive(client, @[@"new-override-redirect", @18, @0, @0, @20, @20]);
        receive(client, @[@"raise-window", @18]);
        receive(client, @[@"raise-window", @{}]);
        receive(client, @[@"raise-window", @0]);
        receive(client, @[@"raise-window"]);
        assert(count == 2);
    }
    return 0;
}
