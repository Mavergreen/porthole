#import <Foundation/Foundation.h>
#import "PortholeClient.h"
#import "PortholeProtocol.h"
#include <assert.h>
#include <string.h>

@interface DrawClient : PortholeClient
@end
@implementation DrawClient
- (void)sendPacket:(NSArray *)packet {}
@end

static NSUInteger draws;
static NSData *expected;
static NSString *expectedEncoding;
static int expectedStride;
static void draw(void *ctx, long wid, int x, int y, int w, int h,
                 const char *encoding, const void *pixels, size_t length, int stride) {
    assert(wid == 17 && x == 2 && y == 3 && w == 2 && h == 2);
    assert([expectedEncoding isEqualToString:@(encoding)]);
    assert(stride == expectedStride && length == expected.length);
    assert(!memcmp(pixels, expected.bytes, length));
    draws++;
}

static void receive(DrawClient *client, id format, NSString *coding, NSData *pixels, int stride) {
    NSDictionary *options = format ? @{@"rgb_format":format} : @{};
    NSArray *packet = @[@"draw", @17, @2, @3, @2, @2, coding, pixels, @8, @(stride), options];
    [client transport:nil didReceivePayload:[PortholeProtocol encodeValue:packet] rawChunks:@{}];
}

static NSData *bytes(const uint8_t *p, size_t n) {
    return [NSData dataWithBytes:p length:n];
}

int main(void) {
    @autoreleasepool {
        rds_callbacks c = {0};
        c.draw = draw;
        DrawClient *client = [[[DrawClient alloc] initWithSocketPath:@"/unused" callbacks:&c] autorelease];

        // Xpra labels CLion's depth-24, 32bpp frames "rgb24/BGRX". The
        // padding was 0, 255, and arbitrary in a single captured window.
        uint8_t bgrx[] = {7,9,11,0, 17,19,21,71, 0,0,0,0, 27,29,31,255, 37,39,41,140};
        uint8_t opaque[] = {7,9,11,255, 17,19,21,255, 27,29,31,255, 37,39,41,255};
        expected = bytes(opaque, sizeof opaque);
        expectedEncoding = @"rgb32";
        expectedStride = 8;
        receive(client, @"BGRX", @"rgb24", bytes(bgrx, sizeof bgrx), 12);

        uint8_t rgbx[] = {11,9,7,0, 21,19,17,71, 0,0,0,0, 31,29,27,255, 41,39,37,140};
        receive(client, [@"RGBX" dataUsingEncoding:NSUTF8StringEncoding], @"rgb24",
                bytes(rgbx, sizeof rgbx), 12);

        // True alpha survives the channel swap and the direct BGRA path.
        uint8_t rgba[] = {11,9,7,0, 21,19,17,71, 31,29,27,255, 41,39,37,140};
        uint8_t bgra[] = {7,9,11,0, 17,19,21,71, 27,29,31,255, 37,39,41,140};
        expected = bytes(bgra, sizeof bgra);
        receive(client, @"RGBA", @"rgb32", bytes(rgba, sizeof rgba), 8);
        receive(client, @"BGRA", @"rgb32", bytes(bgra, sizeof bgra), 8);

        // A two-pixel RGB row can have an eight-byte stride. Format,
        // instead of stride, determines how many source bytes are in a pixel.
        uint8_t rgb[] = {11,9,7, 21,19,17, 0,0, 31,29,27, 41,39,37};
        expected = bytes(opaque, sizeof opaque);
        receive(client, @"RGB", @"rgb24", bytes(rgb, sizeof rgb), 8);

        receive(client, @"BGRX", @"rgb24", bytes(bgrx, sizeof bgrx - 1), 12);
        receive(client, @"BGRX", @"rgb24", bytes(bgrx, sizeof bgrx), 7);
        receive(client, @"mislabelled", @"rgb24", bytes(rgb, sizeof rgb), 8);
        assert(draws == 5);

        // Non-RGB images are still delivered unmodified.
        expected = bytes(rgb, sizeof rgb);
        expectedEncoding = @"png";
        expectedStride = 0;
        receive(client, nil, @"png", expected, 0);
        assert(draws == 6);
    }
    puts("test_draw_wire: OK");
    return 0;
}
