#import <Foundation/Foundation.h>

// Run on a dedicated worker with a connected private Unix socket. The caller
// retains ownership of the socket and can shut it down to stop all capture.
// captureAllowed controls whether the session can expose capture devices.
void PortholeRunDeviceSession(int fd, NSString *app, NSData *salt, BOOL camera, BOOL captureAllowed);

@interface PortholeDeviceBridge : NSObject
@property(readonly) BOOL running;
@property BOOL captureAllowed;
- (instancetype)initWithSocketPath:(NSString *)path app:(NSString *)app salt:(NSData *)salt camera:(BOOL)camera;
- (void)start;
- (void)stop;
@end
