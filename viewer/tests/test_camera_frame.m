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
        NSDictionary *settings = PortholeCameraOutputSettings(NO);
        matches = matches
            && [settings[(NSString *)kCVPixelBufferWidthKey] intValue] == PortholeCameraWidth
            && [settings[(NSString *)kCVPixelBufferHeightKey] intValue] == PortholeCameraHeight
            && [settings[(NSString *)kCVPixelBufferPixelFormatTypeKey] unsignedIntValue] == kCVPixelFormatType_32BGRA;
        matches = matches && [PortholeCameraOutputSettings(YES)[(NSString *)kCVPixelBufferPixelFormatTypeKey]
                                  unsignedIntValue] == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;

        // NV12: a padded luma plane, then a padded interleaved chroma plane, packed back to back.
        const size_t lumaStride = width + 32, chromaStride = width + 16;
        uint8_t *luma = calloc(height, lumaStride), *chroma = calloc(height / 2, chromaStride);
        if (!luma || !chroma) return 1;
        for (size_t row = 0; row < height; row++) memset(luma + row * lumaStride, row % 251, width);
        for (size_t row = 0; row < height / 2; row++) memset(chroma + row * chromaStride, 255 - row % 200, width);
        void *planes[] = {luma, chroma};
        size_t widths[] = {width, width / 2}, heights[] = {height, height / 2}, strides[] = {lumaStride, chromaStride};
        status = CVPixelBufferCreateWithPlanarBytes(NULL, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                                    NULL, 0, 2, planes, widths, heights, strides, NULL, NULL, NULL, &pixels);
        if (status != kCVReturnSuccess) return 1;
        packed = PortholeCopyCameraFrame(pixels);
        matches = matches && packed.length == width * height * 3 / 2;
        for (size_t row = 0; matches && row < height; row++)
            matches = memcmp((const uint8_t *)packed.bytes + row * width, luma + row * lumaStride, width) == 0;
        for (size_t row = 0; matches && row < height / 2; row++)
            matches = memcmp((const uint8_t *)packed.bytes + width * height + row * width,
                             chroma + row * chromaStride, width) == 0;
        [packed release];
        CVPixelBufferRelease(pixels);
        free(luma);
        free(chroma);
        return matches ? 0 : 1;
    }
}
