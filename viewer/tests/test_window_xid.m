#import <Foundation/Foundation.h>
#import "PortholeWindowTitles.h"
#include <assert.h>

int main(void) {
    @autoreleasepool {
        assert(PortholeXidFromMetadata(@{@"xid": @"0x1e00007"}) == 0x1e00007);
        assert(PortholeXidFromMetadata(@{@"xid": @(31457287)}) == 31457287);
        assert(PortholeXidFromMetadata(@{}) == 0);
        assert(PortholeXidFromMetadata(@{@"xid": @"junk"}) == 0);
        assert(PortholeXidFromMetadata(nil) == 0);
        assert(PortholeXidFromMetadata(@{@"xid": @"-0x5"}) == 0);
        printf("test_window_xid: OK\n");
    }
    return 0;
}
