#import <Foundation/Foundation.h>
#import <AudioToolbox/AudioToolbox.h>

// A single device-bound stream. Call the methods from one owner thread.
// Playback uses stereo PCM and capture uses mono PCM, both signed 16-bit
// little-endian at 48 kHz. All buffering is bounded and kept in memory.
@interface PortholePCMStream : NSObject
- (instancetype)initForInput:(BOOL)input deviceUID:(NSString *)uid;
- (OSStatus)open;
- (BOOL)writePlaybackBytes:(const void *)bytes length:(NSUInteger)length;
- (NSUInteger)readCaptureBytes:(void *)bytes capacity:(NSUInteger)capacity;
- (void)close;
@end
