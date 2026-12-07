#import <Foundation/Foundation.h>
#import <CoreVideo/CoreVideo.h>
#import "PortholeCameraCapture.h"

int main(void) {
    @autoreleasepool {
        const size_t width = PortholeCameraWidth, height = PortholeCameraHeight;
        const size_t stride = width * 4 + 64;
        uint8_t *source = calloc(height, stride);
        if (!source) return 1;
        memset(source, 0xff, height * stride);
        for (size_t row = 0; row < height; row++) memset(source + row * stride, row % 251, width * 4);
        CVPixelBufferRef pixels = NULL;
        CVReturn status = CVPixelBufferCreateWithBytes(NULL, width, height, kCVPixelFormatType_32BGRA,
                                                      source, stride, NULL, NULL, NULL, &pixels);
        if (status != kCVReturnSuccess) { free(source); return 1; }
        NSData *packed = PortholeCopyCameraFrame(pixels);
        BOOL matches = packed.length == width * height * 4;
        for (size_t row = 0; matches && row < height; row++)
            matches = memcmp((const uint8_t *)packed.bytes + row * width * 4, source + row * stride, width * 4) == 0;
        [packed release];
        CVPixelBufferRelease(pixels);
        status = CVPixelBufferCreateWithBytes(NULL, width, height, kCVPixelFormatType_32ARGB,
                                              source, stride, NULL, NULL, NULL, &pixels);
        if (status != kCVReturnSuccess) { free(source); return 1; }
        packed = PortholeCopyCameraFrame(pixels);
        matches = matches && packed == nil;
        [packed release];
        CVPixelBufferRelease(pixels);
        free(source);
        NSDictionary *settings = PortholeCameraOutputSettings();
        matches = matches
            && [settings[(NSString *)kCVPixelBufferWidthKey] intValue] == PortholeCameraWidth
            && [settings[(NSString *)kCVPixelBufferHeightKey] intValue] == PortholeCameraHeight
            && [settings[(NSString *)kCVPixelBufferPixelFormatTypeKey] unsignedIntValue] == kCVPixelFormatType_32BGRA;
        return matches ? 0 : 1;
    }
}
