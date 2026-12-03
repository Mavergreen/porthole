#import <Foundation/Foundation.h>

extern NSString * const PortholeDeviceInput;
extern NSString * const PortholeDeviceOutput;
extern NSString * const PortholeDeviceCamera;

@interface PortholeDevice : NSObject
@property(readonly, copy) NSString *kind;
@property(readonly, copy) NSString *uid;
@property(readonly, copy) NSString *name;
+ (instancetype)defaultAudioDeviceWithKind:(NSString *)kind deviceName:(NSString *)name;
+ (instancetype)deviceWithKind:(NSString *)kind uid:(NSString *)uid name:(NSString *)name;
// Linux sees this identity instead of the Mac's hardware UID. Use the same
// installation salt across launches and a different app identifier per wrapper.
- (NSString *)endpointIDForApp:(NSString *)app salt:(NSData *)salt;
@end

PortholeDevice *PortholeDeviceWithUID(NSArray *devices, NSString *kind, NSString *uid);

@interface PortholeDeviceInventory : NSObject
+ (NSArray *)devices;
+ (NSArray *)audioDevices;
+ (NSString *)defaultAudioDeviceUIDForKind:(NSString *)kind;
@end
