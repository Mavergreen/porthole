#import "PortholeDeviceSession.h"
#import "PortholeDeviceInventory.h"
#import "PortholePCMStream.h"
#import "PortholeCameraCapture.h"
#import <arpa/inet.h>
#import <errno.h>
#import <poll.h>
#import <sys/socket.h>
#import <sys/un.h>
#import <unistd.h>

enum { ControlFrame = 1, PCMFrame = 2, VideoFrame = 3, MaxControl = 32768, MaxPCM = 3840, MaxStreams = 8 };

static BOOL TransferBytes(int fd, void *bytes, size_t length, BOOL writing) {
    uint8_t *cursor = bytes;
    while (length > 0) {
        ssize_t count = writing ? send(fd, cursor, length, 0) : recv(fd, cursor, length, 0);
        if (count < 0 && errno == EINTR) continue;
        if (count <= 0) return NO;
        cursor += count;
        length -= count;
    }
    return YES;
}

static BOOL WriteFrame(int fd, uint8_t type, const void *bytes, uint32_t length) {
    uint8_t header[5] = { type };
    uint32_t encodedLength = htonl(length);
    memcpy(header + 1, &encodedLength, sizeof(encodedLength));
    return TransferBytes(fd, header, sizeof(header), YES) &&
           TransferBytes(fd, (void *)bytes, length, YES);
}

static BOOL WriteControl(int fd, NSDictionary *message) {
    NSData *data = [NSJSONSerialization dataWithJSONObject:message options:0 error:NULL];
    return data.length && data.length <= MaxControl && WriteFrame(fd, ControlFrame, data.bytes, (uint32_t)data.length);
}

static NSDictionary *DeviceCatalog(NSString *app, NSData *salt, BOOL allowCapture, BOOL camera) {
    NSMutableDictionary *catalog = [NSMutableDictionary dictionary];
    NSCharacterSet *controls = [NSCharacterSet controlCharacterSet];
    if (camera && !allowCapture) return catalog;
    NSArray *devices = camera ? [PortholeDeviceInventory devices] : [PortholeDeviceInventory audioDevices];
    if (!camera) {
        for (NSString *kind in (allowCapture ? @[PortholeDeviceOutput, PortholeDeviceInput] : @[PortholeDeviceOutput])) {
            NSString *uid = [PortholeDeviceInventory defaultAudioDeviceUIDForKind:kind];
            if (!uid) continue;
            PortholeDevice *hardware = PortholeDeviceWithUID(devices, kind, uid);
            PortholeDevice *device = [PortholeDevice defaultAudioDeviceWithKind:kind deviceName:hardware.name];
            NSString *endpoint = [device endpointIDForApp:app salt:salt];
            if (endpoint) catalog[endpoint] = device;
        }
    }
    for (PortholeDevice *device in devices) {
        if (camera != [device.kind isEqual:PortholeDeviceCamera]) continue;
        if (!allowCapture && [device.kind isEqual:PortholeDeviceInput]) continue;
        if (device.name.length == 0 || [device.name lengthOfBytesUsingEncoding:NSUTF8StringEncoding] > 256 ||
            [device.name rangeOfCharacterFromSet:controls].location != NSNotFound) continue;
        NSString *endpoint = [device endpointIDForApp:app salt:salt];
        if (endpoint) catalog[endpoint] = device;
        if (catalog.count == (camera ? 16 : 64)) break;
    }
    return catalog;
}

static BOOL PublishDevices(int fd, NSDictionary *catalog) {
    NSMutableArray *devices = [NSMutableArray array];
    for (NSString *endpoint in catalog) {
        PortholeDevice *device = catalog[endpoint];
        NSMutableDictionary *item = [NSMutableDictionary dictionaryWithDictionary:
            @{@"kind":device.kind, @"endpoint_id":endpoint, @"label":device.name}];
        if (!device.uid) item[@"system_default"] = @YES;
        [devices addObject:item];
    }
    return WriteControl(fd, @{@"type":@"catalog", @"version":@1, @"devices":devices});
}

static BOOL MatchingCatalog(NSDictionary *a, NSDictionary *b) {
    if (a.count != b.count) return NO;
    for (NSString *endpoint in a) {
        PortholeDevice *device = a[endpoint];
        if (![device.name isEqual:[b[endpoint] name]]) return NO;
    }
    return YES;
}

static BOOL HandleControl(int fd, NSDictionary *message, NSDictionary *catalog, NSMutableDictionary *streams,
                          NSMutableDictionary *endpoints, NSMutableDictionary *routes,
                          uint32_t *latestStream, BOOL *catalogReady, BOOL camera, BOOL (^captureAllowed)(void)) {
    NSString *type = message[@"type"];
    if ([type isEqual:@"catalog-ready"] && [message[@"version"] isEqual:@1]) {
        *catalogReady = YES;
        return YES;
    }
    NSNumber *stream = message[@"stream"];
    if (![stream isKindOfClass:[NSNumber class]] || stream.doubleValue < 1 ||
        stream.doubleValue > UINT32_MAX || stream.doubleValue != stream.unsignedIntValue) return NO;
    if ([type isEqual:@"close"] && stream.unsignedIntValue <= *latestStream) {
        [streams removeObjectForKey:stream];
        [endpoints removeObjectForKey:stream];
        [routes removeObjectForKey:stream];
        return YES;
    }
    if (![type isEqual:@"open"] || !*catalogReady || stream.unsignedIntValue <= *latestStream) return NO;
    *latestStream = stream.unsignedIntValue;
    NSString *endpoint = message[@"endpoint_id"];
    PortholeDevice *device = [endpoint isKindOfClass:[NSString class]] ? catalog[endpoint] : nil;
    BOOL captures = camera || [device.kind isEqual:PortholeDeviceInput];
    if (device && [device.kind isEqual:message[@"kind"]] && streams.count < MaxStreams &&
        (!captures || captureAllowed()) && ![[endpoints allValues] containsObject:endpoint]) {
        id media = nil;
        BOOL opened = NO;
        NSString *uid = device.uid ?: [PortholeDeviceInventory defaultAudioDeviceUIDForKind:device.kind];
        if (camera) {
            PortholeCameraCapture *capture = [[PortholeCameraCapture alloc] init];
            opened = [capture openCameraUID:device.uid error:NULL];
            media = capture;
        } else {
            PortholePCMStream *audio = [[PortholePCMStream alloc]
                initForInput:[device.kind isEqual:PortholeDeviceInput] deviceUID:uid];
            opened = [audio open] == noErr;
            media = audio;
        }
        if (opened && captures && !captureAllowed()) opened = NO;
        if (opened) {
            streams[stream] = media;
            endpoints[stream] = endpoint;
            if (uid) routes[stream] = uid;
        }
        [media release];
        if (opened) return WriteControl(fd, @{@"type":@"opened", @"stream":stream});
    }
    return WriteControl(fd, @{@"type":@"close", @"stream":stream});
}

static BOOL ReadFrame(int fd, NSDictionary *catalog, NSMutableDictionary *streams, NSMutableDictionary *endpoints,
                      NSMutableDictionary *routes, uint32_t *latestStream, BOOL *catalogReady, BOOL camera, BOOL (^captureAllowed)(void)) {
    uint8_t header[5];
    uint32_t length;
    if (!TransferBytes(fd, header, sizeof(header), NO)) return NO;
    memcpy(&length, header + 1, sizeof(length));
    length = ntohl(length);
    if (header[0] == ControlFrame && length > 0 && length <= MaxControl) {
        NSMutableData *data = [NSMutableData dataWithLength:length];
        if (!TransferBytes(fd, data.mutableBytes, length, NO)) return NO;
        NSDictionary *message = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
        return [message isKindOfClass:[NSDictionary class]] &&
            HandleControl(fd, message, catalog, streams, endpoints, routes, latestStream, catalogReady, camera, captureAllowed);
    }
    uint8_t pcm[MaxPCM + sizeof(uint32_t)];
    if (camera || header[0] != PCMFrame || length <= sizeof(uint32_t) || length > sizeof(pcm) ||
        (length - sizeof(uint32_t)) % 4 || !TransferBytes(fd, pcm, length, NO)) return NO;
    uint32_t streamID;
    memcpy(&streamID, pcm, sizeof(streamID));
    streamID = ntohl(streamID);
    if (!streamID || streamID > *latestStream) return NO;
    NSNumber *stream = @(streamID);
    PortholePCMStream *media = streams[stream];
    PortholeDevice *device = catalog[endpoints[stream] ?: @""];
    if (media && ![device.kind isEqual:PortholeDeviceOutput]) return NO;
    [media writePlaybackBytes:pcm + sizeof(streamID) length:length - sizeof(streamID)];
    return YES;
}

static BOOL SendCapture(int fd, NSDictionary *streams) {
    uint8_t payload[1920 + sizeof(uint32_t)];
    for (NSNumber *stream in streams) {
        NSUInteger length = [streams[stream] readCaptureBytes:payload + sizeof(uint32_t) capacity:1920];
        if (!length) continue;
        uint32_t encoded = htonl(stream.unsignedIntValue);
        memcpy(payload, &encoded, sizeof(encoded));
        if (!WriteFrame(fd, PCMFrame, payload, (uint32_t)(length + sizeof(encoded)))) return NO;
    }
    return YES;
}

static BOOL SendVideo(int fd, NSMutableDictionary *streams, NSMutableDictionary *endpoints, NSMutableDictionary *routes) {
    for (NSNumber *stream in [streams allKeys]) {
        PortholeCameraCapture *capture = streams[stream];
        if ([capture isStalled]) {
            [streams removeObjectForKey:stream];
            [endpoints removeObjectForKey:stream];
            [routes removeObjectForKey:stream];
            if (!WriteControl(fd, @{@"type":@"close", @"stream":stream})) return NO;
            continue;
        }
        NSData *frame = [capture takeLatestFrame];
        if (!frame) continue;
        uint32_t encoded = htonl(stream.unsignedIntValue);
        NSMutableData *payload = [NSMutableData dataWithCapacity:sizeof(encoded) + frame.length];
        [payload appendBytes:&encoded length:sizeof(encoded)];
        [payload appendData:frame];
        if (!WriteFrame(fd, VideoFrame, payload.bytes, (uint32_t)payload.length)) return NO;
    }
    return YES;
}

static void RunSession(int fd, NSString *app, NSData *salt, BOOL camera, BOOL (^captureAllowed)(void),
                       void (^captureChanged)(BOOL)) {
    struct timeval timeout = {0, 250000};
    int one = 1;
    if (setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout)) ||
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof(timeout)) ||
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one))) return;
    NSMutableDictionary *streams = [[NSMutableDictionary alloc] init];
    NSMutableDictionary *endpoints = [[NSMutableDictionary alloc] init];
    NSMutableDictionary *routes = [[NSMutableDictionary alloc] init];
    BOOL microphone = captureAllowed();
    NSDictionary *catalog = [DeviceCatalog(app, salt, microphone, camera) copy];
    BOOL connected = PublishDevices(fd, catalog);
    BOOL catalogReady = NO;
    uint32_t latestStream = 0;
    BOOL capturing = NO;
    NSTimeInterval nextRefresh = [NSProcessInfo processInfo].systemUptime + 2;
    while (connected) {
        @autoreleasepool {
            struct pollfd peer = { .fd = fd, .events = POLLIN };
            int ready = poll(&peer, 1, 10);
            if (ready < 0 && errno == EINTR) continue;
            if (ready < 0 || (peer.revents & (POLLHUP | POLLERR | POLLNVAL))) break;
            BOOL allowed = captureAllowed();
            NSTimeInterval now = [NSProcessInfo processInfo].systemUptime;
            if (allowed != microphone || now >= nextRefresh) {
                microphone = allowed;
                nextRefresh = now + 2;
                NSDictionary *updated = DeviceCatalog(app, salt, microphone, camera);
                for (NSNumber *stream in [endpoints allKeys]) {
                    PortholeDevice *device = updated[endpoints[stream]];
                    if (device && !device.uid && [device.kind isEqual:PortholeDeviceOutput]) {
                        NSString *uid = [PortholeDeviceInventory defaultAudioDeviceUIDForKind:PortholeDeviceOutput];
                        if (![uid isEqual:routes[stream]]) {
                            [streams removeObjectForKey:stream];
                            [routes removeObjectForKey:stream];
                            PortholePCMStream *output = [[PortholePCMStream alloc] initForInput:NO deviceUID:uid];
                            if ([output open] == noErr) {
                                streams[stream] = output;
                                routes[stream] = uid;
                            }
                            [output release];
                        }
                        continue;
                    }
                    if (device && !device.uid) {
                        BOOL present = NO;
                        for (PortholeDevice *physical in [updated allValues]) {
                            if ([physical.kind isEqual:device.kind] && [physical.uid isEqual:routes[stream]]) {
                                present = YES;
                                break;
                            }
                        }
                        if (!present) device = nil;
                    }
                    if (device) continue;
                    [streams removeObjectForKey:stream];
                    [endpoints removeObjectForKey:stream];
                    [routes removeObjectForKey:stream];
                    if (!WriteControl(fd, @{@"type":@"close", @"stream":stream})) {
                        connected = NO;
                        break;
                    }
                }
                if (!connected) break;
                if (!MatchingCatalog(updated, catalog)) {
                    [catalog release];
                    catalog = [updated copy];
                    if (!connected || !PublishDevices(fd, catalog)) break;
                }
            }
            if (ready > 0 && !ReadFrame(fd, catalog, streams, endpoints, routes, &latestStream, &catalogReady, camera, captureAllowed)) break;
            if (captureAllowed() != microphone) continue;
            BOOL inputActive = NO;
            for (NSString *endpoint in [endpoints allValues]) {
                PortholeDevice *device = catalog[endpoint];
                if (camera || [device.kind isEqual:PortholeDeviceInput]) { inputActive = YES; break; }
            }
            if (inputActive != capturing) {
                capturing = inputActive;
                if (captureChanged) captureChanged(capturing);
            }
            if (!(camera ? SendVideo(fd, streams, endpoints, routes) : SendCapture(fd, streams))) break;
        }
    }
    [catalog release];
    [endpoints release];
    [routes release];
    [streams release];
    if (capturing && captureChanged) captureChanged(NO);
}

void PortholeRunDeviceSession(int fd, NSString *app, NSData *salt, BOOL camera, BOOL captureAllowed) {
    RunSession(fd, app, salt, camera, ^BOOL { return captureAllowed; }, nil);
}

@implementation PortholeDeviceBridge {
    NSString *_path;
    NSString *_app;
    NSData *_salt;
    dispatch_queue_t _worker;
    NSUInteger _generation;
    BOOL _capturing;
    BOOL _running;
    BOOL _captureAllowed;
    BOOL _camera;
    int _socket;
}

- (instancetype)initWithSocketPath:(NSString *)path app:(NSString *)app salt:(NSData *)salt camera:(BOOL)camera {
    if ((self = [super init])) {
        _camera = camera;
        _path = [path copy];
        _app = [app copy];
        _salt = [salt copy];
        _worker = dispatch_queue_create("dev.mavergreen.porthole.device-session", DISPATCH_QUEUE_SERIAL);
        _socket = -1;
    }
    return self;
}

- (BOOL)captureInUse {
    @synchronized(self) { return _capturing; }
}

- (BOOL)running {
    @synchronized(self) { return _running; }
}

- (BOOL)captureAllowed {
    @synchronized(self) { return _captureAllowed; }
}

- (void)setCaptureAllowed:(BOOL)allowed {
    @synchronized(self) { _captureAllowed = allowed; }
}

- (void)start {
    struct sockaddr_un address = { .sun_family = AF_UNIX };
    if (strlcpy(address.sun_path, [_path fileSystemRepresentation], sizeof(address.sun_path)) >= sizeof(address.sun_path))
        return;
    [self stop];
    NSUInteger generation;
    @synchronized(self) {
        generation = _generation;
        _running = YES;
    }
    dispatch_async(_worker, ^{
        @autoreleasepool {
            int fd = socket(AF_UNIX, SOCK_STREAM, 0);
            @synchronized(self) {
                if (fd < 0 || generation != _generation) {
                    if (fd >= 0) close(fd);
                    if (generation == _generation) _running = NO;
                    return;
                }
                _socket = fd;
            }
            if (connect(fd, (struct sockaddr *)&address, (socklen_t)SUN_LEN(&address)) == 0) {
                BOOL active;
                @synchronized(self) { active = generation == _generation; }
                if (active) RunSession(fd, _app, _salt, _camera, ^BOOL {
                    @synchronized(self) {
                        return generation == _generation && _captureAllowed;
                    }
                }, ^(BOOL activeCapture) {
                    @synchronized(self) {
                        if (generation == _generation) _capturing = activeCapture;
                    }
                });
            }
            @synchronized(self) {
                _socket = -1;
                if (generation == _generation) _running = NO;
                close(fd);
            }
        }
    });
}

- (void)stop {
    @synchronized(self) {
        _generation++;
        _running = NO;
        _capturing = NO;
        if (_socket >= 0) shutdown(_socket, SHUT_RDWR);
    }
}

- (void)dealloc {
    [_path release];
    [_app release];
    [_salt release];
    dispatch_release(_worker);
    [super dealloc];
}
@end
