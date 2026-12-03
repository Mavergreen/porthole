#import "PortholeDeviceInventory.h"
#import <AVFoundation/AVFoundation.h>
#import <CoreAudio/CoreAudio.h>
#import <CommonCrypto/CommonHMAC.h>
#import <CommonCrypto/CommonDigest.h>

NSString * const PortholeDeviceInput = @"input";
NSString * const PortholeDeviceOutput = @"output";
NSString * const PortholeDeviceCamera = @"camera";

@implementation PortholeDevice
+ (instancetype)deviceWithKind:(NSString *)kind uid:(NSString *)uid name:(NSString *)name {
    if (!kind.length || !uid.length || !name.length) return nil;
    PortholeDevice *device = [[[self alloc] init] autorelease];
    device->_kind = [kind copy];
    device->_uid = [uid copy];
    device->_name = [name copy];
    return device;
}
+ (instancetype)defaultAudioDeviceWithKind:(NSString *)kind deviceName:(NSString *)name {
    PortholeDevice *device = [[[self alloc] init] autorelease];
    device->_kind = [kind copy];
    NSString *label = name.length ? [NSString stringWithFormat:@"System Default (%@)", name] : @"System Default";
    if ([label lengthOfBytesUsingEncoding:NSUTF8StringEncoding] > 256 ||
        [label rangeOfCharacterFromSet:[NSCharacterSet controlCharacterSet]].location != NSNotFound) {
        label = @"System Default";
    }
    device->_name = [label copy];
    return device;
}
- (NSString *)endpointIDForApp:(NSString *)app salt:(NSData *)salt {
    if (!app.length || !salt.length) return nil;
    NSMutableData *identity = [NSMutableData data];
    for (NSString *part in @[app, _kind, _uid ?: @""]) {
        NSData *bytes = [part dataUsingEncoding:NSUTF8StringEncoding];
        if (!bytes || bytes.length > UINT32_MAX) return nil;
        uint32_t length = CFSwapInt32HostToBig((uint32_t)bytes.length);
        [identity appendBytes:&length length:sizeof(length)];
        [identity appendData:bytes];
    }
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CCHmac(kCCHmacAlgSHA256, salt.bytes, salt.length, identity.bytes, identity.length, digest);
    NSMutableString *hex = [NSMutableString stringWithCapacity:sizeof(digest) * 2];
    for (NSUInteger i = 0; i < sizeof(digest); ++i) [hex appendFormat:@"%02x", digest[i]];
    return hex;
}
- (void)dealloc {
    [_kind release]; [_uid release]; [_name release];
    [super dealloc];
}
@end

PortholeDevice *PortholeDeviceWithUID(NSArray *devices, NSString *kind, NSString *uid) {
    for (PortholeDevice *device in devices)
        if ([device.kind isEqual:kind] && [device.uid isEqual:uid]) return device;
    return nil;
}

static AudioObjectPropertyAddress address(AudioObjectPropertySelector property, AudioObjectPropertyScope scope) {
    AudioObjectPropertyAddress result = {property, scope, kAudioObjectPropertyElementMaster};
    return result;
}

static NSString *audioString(AudioDeviceID device, AudioObjectPropertySelector property) {
    AudioObjectPropertyAddress key = address(property, kAudioObjectPropertyScopeGlobal);
    CFStringRef value = NULL;
    UInt32 size = sizeof(value);
    if (AudioObjectGetPropertyData(device, &key, 0, NULL, &size, &value) != noErr || !value)
        return nil;
    return [(NSString *)value autorelease]; // Core Audio transfers the CFString reference.
}

static BOOL hasStreams(AudioDeviceID device, AudioObjectPropertyScope scope) {
    AudioObjectPropertyAddress key = address(kAudioDevicePropertyStreams, scope);
    UInt32 size = 0;
    return AudioObjectGetPropertyDataSize(device, &key, 0, NULL, &size) == noErr && size > 0;
}

@implementation PortholeDeviceInventory
+ (NSArray *)audioDevices {
    AudioObjectPropertyAddress key = address(kAudioHardwarePropertyDevices, kAudioObjectPropertyScopeGlobal);
    UInt32 size = 0;
    if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &key, 0, NULL, &size) != noErr || !size)
        return @[];
    NSMutableData *buffer = [NSMutableData dataWithLength:size];
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &key, 0, NULL, &size, buffer.mutableBytes) != noErr)
        return @[];
    const AudioDeviceID *ids = buffer.bytes;
    NSMutableArray *devices = [NSMutableArray array];
    for (NSUInteger i = 0; i < size / sizeof(*ids); ++i) {
        NSString *uid = audioString(ids[i], kAudioDevicePropertyDeviceUID);
        NSString *name = audioString(ids[i], kAudioObjectPropertyName);
        if (!uid.length || !name.length) continue;
        if (hasStreams(ids[i], kAudioDevicePropertyScopeInput))
            [devices addObject:[PortholeDevice deviceWithKind:PortholeDeviceInput uid:uid name:name]];
        if (hasStreams(ids[i], kAudioDevicePropertyScopeOutput))
            [devices addObject:[PortholeDevice deviceWithKind:PortholeDeviceOutput uid:uid name:name]];
    }
    return devices;
}
+ (NSArray *)devices {
    NSMutableArray *devices = [NSMutableArray arrayWithArray:[self audioDevices]];
    for (AVCaptureDevice *camera in [AVCaptureDevice devicesWithMediaType:AVMediaTypeVideo]) {
        PortholeDevice *device = [PortholeDevice deviceWithKind:PortholeDeviceCamera uid:camera.uniqueID name:camera.localizedName];
        if (device) [devices addObject:device];
    }
    return devices;
}
+ (NSString *)defaultAudioDeviceUIDForKind:(NSString *)kind {
    AudioObjectPropertySelector selector;
    if ([kind isEqual:PortholeDeviceOutput]) selector = kAudioHardwarePropertyDefaultOutputDevice;
    else if ([kind isEqual:PortholeDeviceInput]) selector = kAudioHardwarePropertyDefaultInputDevice;
    else return nil;
    AudioObjectPropertyAddress key = address(selector, kAudioObjectPropertyScopeGlobal);
    AudioDeviceID device = kAudioObjectUnknown;
    UInt32 size = sizeof(device);
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &key, 0, NULL, &size, &device) != noErr ||
        device == kAudioObjectUnknown) return nil;
    return audioString(device, kAudioDevicePropertyDeviceUID);
}
@end
