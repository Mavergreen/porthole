#import <Foundation/Foundation.h>
#import "PortholeDeviceInventory.h"
#include <assert.h>

int main(int argc, const char **argv) {
    @autoreleasepool {
        PortholeDevice *input = [PortholeDevice deviceWithKind:PortholeDeviceInput uid:@"hardware" name:@"USB Audio"];
        PortholeDevice *output = [PortholeDevice deviceWithKind:PortholeDeviceOutput uid:@"hardware" name:@"USB Audio"];
        PortholeDevice *another = [PortholeDevice deviceWithKind:PortholeDeviceInput uid:@"another" name:@"USB Audio"];
        NSData *salt = [@"fixture seed" dataUsingEncoding:NSUTF8StringEncoding];
        NSString *first = [input endpointIDForApp:@"signal" salt:salt];
        assert(first.length == 64 && [first isEqual:[input endpointIDForApp:@"signal" salt:salt]]);
        assert(![first isEqual:[output endpointIDForApp:@"signal" salt:salt]]);
        assert(![first isEqual:[another endpointIDForApp:@"signal" salt:salt]]);
        assert(![first isEqual:[input endpointIDForApp:@"thunderbird" salt:salt]]);
        assert(PortholeDeviceWithUID(@[input,output], PortholeDeviceOutput, @"hardware") == output);
        assert(PortholeDeviceWithUID(@[input], PortholeDeviceOutput, @"hardware") == nil);
        if (argc > 1 && strcmp(argv[1], "--list") == 0) {
            for (PortholeDevice *device in [PortholeDeviceInventory devices])
                printf("%s: %s\n", device.kind.UTF8String, device.name.UTF8String);
        }
    }
}
