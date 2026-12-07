#import <Foundation/Foundation.h>
#import "PortholeDeviceInventory.h"
#import "PortholeDeviceSession.h"
#import "PortholePCMStream.h"
#import "PortholeCameraCapture.h"
#import <arpa/inet.h>
#import <stdatomic.h>
#import <sys/socket.h>
#import <unistd.h>

#define CHECK(expression) do { if (!(expression)) { NSLog(@"Failed line %d: %s", __LINE__, #expression); exit(1); } } while (0)

static _Atomic(int) captureCount;
static _Atomic(int) playbackCount;

@implementation PortholeDevice
+ (instancetype)deviceWithKind:(NSString *)kind uid:(NSString *)uid name:(NSString *)name {
    PortholeDevice *device = [[[self alloc] init] autorelease];
    device->_kind = [kind copy];
    device->_uid = [uid copy];
    device->_name = [name copy];
    return device;
}
+ (instancetype)defaultAudioDeviceWithKind:(NSString *)kind deviceName:(NSString *)name {
    return [self deviceWithKind:kind uid:nil name:@"System Default"];
}
- (NSString *)endpointIDForApp:(NSString *)app salt:(NSData *)salt { return self.uid; }
- (void)dealloc { [_kind release]; [_uid release]; [_name release]; [super dealloc]; }
@end

NSString * const PortholeDeviceInput = @"input";
NSString * const PortholeDeviceOutput = @"output";
NSString * const PortholeDeviceCamera = @"camera";

PortholeDevice *PortholeDeviceWithUID(NSArray *devices, NSString *kind, NSString *uid) {
    for (PortholeDevice *device in devices)
        if ([device.kind isEqual:kind] && [device.uid isEqual:uid]) return device;
    return nil;
}


@implementation PortholeDeviceInventory
+ (NSArray *)audioDevices {
    return @[[PortholeDevice deviceWithKind:@"input" uid:@"mic1" name:@"Fixture"],
             [PortholeDevice deviceWithKind:@"input" uid:@"mic2" name:@"Fixture"],
             [PortholeDevice deviceWithKind:@"output" uid:@"speaker1" name:@"Speaker"]];
}
+ (NSArray *)devices {
    return [[self audioDevices] arrayByAddingObject:[PortholeDevice deviceWithKind:@"camera" uid:@"cam1" name:@"Fixture Camera"]];
}
+ (NSString *)defaultAudioDeviceUIDForKind:(NSString *)kind { return nil; }
@end

@implementation PortholePCMStream {
    BOOL _open;
    BOOL _input;
}
- (instancetype)initForInput:(BOOL)input deviceUID:(NSString *)uid {
    if ((self = [super init])) {
        _input = input;
        CHECK([uid isEqual:input ? @"mic2" : @"speaker1"]);
    }
    return self;
}
- (OSStatus)open {
    _open = YES;
    if (_input) atomic_fetch_add(&captureCount, 1);
    return noErr;
}
- (BOOL)writePlaybackBytes:(const void *)bytes length:(NSUInteger)length {
    CHECK(_open && !_input && length == 4 && ((const char *)bytes)[0] == 0x31);
    atomic_fetch_add(&playbackCount, 1);
    return YES;
}
- (NSUInteger)readCaptureBytes:(void *)bytes capacity:(NSUInteger)capacity { return 0; }
- (void)close {
    if (_open && _input) atomic_fetch_sub(&captureCount, 1);
    _open = NO;
}
- (void)dealloc { [self close]; [super dealloc]; }
@end

static BOOL lastCameraNV12;

@implementation PortholeCameraCapture {
    BOOL _open;
}
- (BOOL)openCameraUID:(NSString *)uid nv12:(BOOL)nv12 error:(NSError **)error {
    CHECK([uid isEqual:@"cam1"]);
    lastCameraNV12 = nv12;
    _open = YES;
    atomic_fetch_add(&captureCount, 1);
    return YES;
}
- (NSData *)takeLatestFrame { return nil; }
- (BOOL)isStalled { return NO; }
- (void)close {
    if (_open) atomic_fetch_sub(&captureCount, 1);
    _open = NO;
}
- (void)dealloc { [self close]; [super dealloc]; }
@end

static void WriteFrame(int peer, uint8_t type, NSData *data) {
    uint32_t length = htonl((uint32_t)data.length);
    uint8_t header[5] = {type};
    memcpy(header + 1, &length, 4);
    CHECK(write(peer, header, sizeof(header)) == sizeof(header));
    CHECK(write(peer, data.bytes, data.length) == (ssize_t)data.length);
}
static void Send(int peer, NSDictionary *message) {
    WriteFrame(peer, 1, [NSJSONSerialization dataWithJSONObject:message options:0 error:NULL]);
}
static NSDictionary *Receive(int peer) {
    uint8_t header[5];
    CHECK(recv(peer, header, sizeof(header), MSG_WAITALL) == sizeof(header) && header[0] == 1);
    uint32_t length;
    memcpy(&length, header + 1, 4);
    length = ntohl(length);
    CHECK(length > 0 && length < 32768);
    NSMutableData *data = [NSMutableData dataWithLength:length];
    CHECK(recv(peer, data.mutableBytes, length, MSG_WAITALL) == length);
    return [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
}

static void Session(BOOL camera, BOOL allowCapture) {
    int pair[2];
    CHECK(socketpair(AF_UNIX, SOCK_STREAM, 0, pair) == 0);
    int remote = pair[0], local = pair[1];
    dispatch_group_t worker = dispatch_group_create();
    dispatch_group_async(worker, dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        @autoreleasepool {
            PortholeRunDeviceSession(local, @"test", [NSData data], camera, allowCapture);
            close(local);
        }
    });
    struct timeval timeout = {2, 0};
    CHECK(setsockopt(remote, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout)) == 0);
    NSDictionary *catalog = Receive(remote);
    CHECK([catalog[@"type"] isEqual:@"catalog"] && [catalog[@"devices"] count] == (NSUInteger)(camera ? allowCapture : (allowCapture ? 3 : 1)));
    CHECK(atomic_load(&captureCount) == 0);
    Send(remote, @{@"type":@"catalog-ready", @"version":@1});
    if (camera) {
        Send(remote, @{@"type":@"open", @"stream":@1, @"kind":@"camera", @"endpoint_id":@"cam1"});
        CHECK([Receive(remote)[@"type"] isEqual:allowCapture ? @"opened" : @"close"]);
        CHECK(atomic_load(&captureCount) == (allowCapture ? 1 : 0));
        if (allowCapture) {
            CHECK(!lastCameraNV12);   // an older guest names no format and reads BGRA
            Send(remote, @{@"type":@"close", @"stream":@1});
            Send(remote, @{@"type":@"open", @"stream":@2, @"kind":@"camera", @"endpoint_id":@"cam1",
                           @"format":@"nv12"});
            CHECK([Receive(remote)[@"type"] isEqual:@"opened"] && lastCameraNV12);
        }
    } else {
        Send(remote, @{@"type":@"open", @"stream":@1, @"kind":@"input", @"endpoint_id":@"speaker1"});
        CHECK([Receive(remote)[@"type"] isEqual:@"close"]);
        Send(remote, @{@"type":@"open", @"stream":@2, @"kind":@"input", @"endpoint_id":@"mic2"});
        CHECK([Receive(remote)[@"type"] isEqual:allowCapture ? @"opened" : @"close"]);
        CHECK(atomic_load(&captureCount) == (allowCapture ? 1 : 0));
        Send(remote, @{@"type":@"open", @"stream":@3, @"kind":@"output", @"endpoint_id":@"speaker1"});
        CHECK([Receive(remote)[@"type"] isEqual:@"opened"]);
        const uint8_t bytes[] = {0, 0, 0, 3, 0x31, 0x02, 0x03, 0x04};
        WriteFrame(remote, 2, [NSData dataWithBytes:bytes length:sizeof(bytes)]);
        Send(remote, @{@"type":@"open", @"stream":@4, @"kind":@"input", @"endpoint_id":@"unknown"});
        CHECK([Receive(remote)[@"type"] isEqual:@"close"] && atomic_load(&playbackCount) > 0);
    }
    shutdown(remote, SHUT_RDWR);
    close(remote);
    CHECK(dispatch_group_wait(worker, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC)) == 0);
    CHECK(atomic_load(&captureCount) == 0);
    dispatch_release(worker);
}

int main(void) {
    @autoreleasepool {
        Session(NO, NO);
        Session(NO, YES);
        Session(YES, NO);
        Session(YES, YES);
    }
    return 0;
}
