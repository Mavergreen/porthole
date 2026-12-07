#import <Foundation/Foundation.h>
#import <CoreVideo/CoreVideo.h>

enum { PortholeCameraWidth = 640, PortholeCameraHeight = 480, PortholeCameraFPS = 15 };

// A tightly packed frame: BGRA, or NV12 (the luma plane, then the interleaved chroma plane) from a
// biplanar 4:2:0 buffer. nil for any other format or size.
NSData *PortholeCopyCameraFrame(CVPixelBufferRef pixels) NS_RETURNS_RETAINED;
// The capture output's settings, scaled to the bridge's frame size: a session preset alone doesn't
// size frames (Mavericks hands a C920 at the 640x480 preset 2304x1536 frames). NV12 is 2.6 times
// smaller than BGRA, which matters: the container link carries about 10 MB/s, and 15 BGRA frames
// a second queued in it until the picture ran seconds late.
NSDictionary *PortholeCameraOutputSettings(BOOL nv12);

@interface PortholeCameraCapture : NSObject
// Opening starts the physical camera. Call only after consent and consumer
// demand. An unavailable UID returns NO without opening another camera.
// NV12 only for a guest that asks for it; an older guest reads BGRA.
- (BOOL)openCameraUID:(NSString *)uid nv12:(BOOL)nv12 error:(NSError **)error;
// Call from the same owner thread as open and close. Removes the latest frame.
- (NSData *)takeLatestFrame;
- (BOOL)isStalled;
- (void)close;
@end
