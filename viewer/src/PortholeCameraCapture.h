#import <Foundation/Foundation.h>
#import <CoreVideo/CoreVideo.h>

enum { PortholeCameraWidth = 640, PortholeCameraHeight = 480, PortholeCameraFPS = 15 };

// A tightly packed BGRA frame, or nil when the device delivered another format.
NSData *PortholeCopyCameraFrame(CVPixelBufferRef pixels) NS_RETURNS_RETAINED;

@interface PortholeCameraCapture : NSObject
// Opening starts the physical camera. Call only after consent and consumer
// demand. An unavailable UID returns NO without opening another camera.
- (BOOL)openCameraUID:(NSString *)uid error:(NSError **)error;
// Call from the same owner thread as open and close. Removes the latest frame.
- (NSData *)takeLatestFrame;
- (BOOL)isStalled;
- (void)close;
@end
