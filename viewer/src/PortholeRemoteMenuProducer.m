#import <AppKit/AppKit.h>
#import "PortholeRemoteMenuProducer.h"
#import "PortholeMenuModel.h"
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>
#include <string.h>

@implementation PortholeRemoteMenuProducer {
    NSString *_path;       // for path-based connect (nil when fd given)
    int _fd;
    NSThread *_reader;
    NSLock *_writeLock;
    BOOL _stopped;
    NSUInteger _attempts;
    NSUInteger _revision;
    BOOL _revisioned;
    BOOL _guestMacKeymapActive;
    BOOL _guestMacTextEditingActive;
    BOOL _presented;   // a menu arrived on this connection
    NSArray *_appActions;
}
@synthesize delegate = _delegate;
@synthesize guestMacKeymapActive = _guestMacKeymapActive;
@synthesize guestMacTextEditingActive = _guestMacTextEditingActive;

- (id)initWithSocketPath:(NSString *)path {
    if ((self = [super init])) { _path = [path copy]; _fd = -1; _writeLock = [[NSLock alloc] init]; }
    return self;
}
- (id)initWithFileDescriptor:(int)fd {
    if ((self = [super init])) { _fd = fd; _writeLock = [[NSLock alloc] init]; }
    return self;
}

- (void)start {
    if (_stopped) return;
    if (_fd < 0 && _path) {
        int fd = socket(AF_UNIX, SOCK_STREAM, 0);
        struct sockaddr_un a; memset(&a, 0, sizeof(a));
        a.sun_family = AF_UNIX;
        strncpy(a.sun_path, [_path fileSystemRepresentation], sizeof(a.sun_path)-1);
        if (connect(fd, (struct sockaddr *)&a, sizeof(a)) != 0) {
            close(fd);
            // No producer available: behave as an immediate, quiet end.
            [self performSelectorOnMainThread:@selector(deliverEnd) withObject:nil waitUntilDone:NO];
            return;
        }
        _fd = fd;
    }
    if (_fd < 0) { [self performSelectorOnMainThread:@selector(deliverEnd) withObject:nil waitUntilDone:NO]; return; }
    int one = 1;
    setsockopt(_fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
    [self writeJSON:@{@"t": @"hello", @"v": @1, @"backingPopups": @YES, @"refreshableMenus": @YES,
                      @"guestMacKeymap": @(_allowsGuestMacKeymap)}];
    [_reader release];
    _reader = [[NSThread alloc] initWithTarget:self selector:@selector(readLoop) object:nil];
    [_reader start];
}

- (BOOL)writeJSON:(NSDictionary *)obj {
    NSMutableData *data = [[[NSJSONSerialization dataWithJSONObject:obj options:0 error:NULL] mutableCopy] autorelease];
    if (!data) return NO;
    [data appendBytes:"\n" length:1];
    const char *bytes = data.bytes;
    NSUInteger offset = 0;
    [_writeLock lock];
    while (_fd >= 0 && offset < data.length) {
        ssize_t written = write(_fd, bytes + offset, data.length - offset);
        if (written < 0 && errno == EINTR) continue;
        if (written <= 0) break;
        offset += (NSUInteger)written;
    }
    [_writeLock unlock];
    return offset == data.length;
}

- (void)readLoop {
    NSMutableData *acc = [[NSMutableData alloc] init];
    char buf[4096];
    BOOL producerEnded = NO;
    while (!_stopped && !producerEnded) {
        ssize_t n = read(_fd, buf, sizeof(buf));
        if (n <= 0) break;
        [acc appendBytes:buf length:n];
        if (acc.length > 262144) break;
        // Split complete lines.
        const char *bytes = acc.bytes; NSUInteger start = 0;
        for (NSUInteger i = 0; i < acc.length; i++) {
            if (bytes[i] != '\n') continue;
            NSData *line = [NSData dataWithBytes:bytes + start length:i - start];
            start = i + 1;
            NSDictionary *msg = [NSJSONSerialization JSONObjectWithData:line options:0 error:NULL];
            if (![msg isKindOfClass:[NSDictionary class]]) continue;
            if ([msg[@"t"] isEqual:@"bye"]) {
                // The producer can send bye before closing its side. End this
                // reader and close the socket before scheduling a reconnect.
                producerEnded = YES;
                break;
            }
            [self performSelectorOnMainThread:@selector(deliver:) withObject:msg waitUntilDone:NO
                modes:@[NSDefaultRunLoopMode, NSEventTrackingRunLoopMode]];
            bytes = acc.bytes;  // (unchanged, but explicit)
        }
        if (start) [acc replaceBytesInRange:NSMakeRange(0, start) withBytes:NULL length:0];
    }
    [acc release];
    [_writeLock lock];
    if (_fd >= 0) { close(_fd); _fd = -1; }
    [_writeLock unlock];
    [self performSelectorOnMainThread:@selector(deliverEnd) withObject:nil waitUntilDone:NO];
}

// --- main thread ---
- (void)deliver:(NSDictionary *)msg {
    if (_stopped) return;
    NSString *t = msg[@"t"];
    if ([t isEqualToString:@"menu"]) {
        if (![msg[@"root"] isKindOfClass:[NSArray class]]) return;
        NSArray *nodes = [PortholeMenuNode nodesFromArray:msg[@"root"]];
        NSNumber *revision = msg[@"revision"];
        if (revision) {
            if (![revision isKindOfClass:[NSNumber class]] || revision.integerValue <= 0 ||
                revision.unsignedIntegerValue <= _revision || !nodes.count) return;
            _revisioned = YES;
            _revision = revision.unsignedIntegerValue;
        }
        _presented = YES;
        [_delegate producer:self didSnapshot:nodes];
        if (revision && _delegate) [self writeJSON:@{@"t":@"presented", @"revision":revision}];
    }
    else if ([t isEqualToString:@"actions"]) {
        [_appActions release];
        id actions = msg[@"actions"];
        _appActions = [actions isKindOfClass:[NSArray class]] ? [actions copy] : nil;
        if (_appActions.count) _attempts = 0;
    }
    else if ([t isEqualToString:@"keyboard"]) {
        // Only a producer that has presented a menu speaks for the guest's keymap.
        _guestMacKeymapActive = _allowsGuestMacKeymap && _presented && [msg[@"macKeymap"] isEqual:@YES];
        _guestMacTextEditingActive = _guestMacKeymapActive && ![msg[@"macTextEditing"] isEqual:@NO];
    }
    else if ([t isEqualToString:@"delta"])
        [_delegate producer:self didDelta:msg[@"changes"]];
    else if ([t isEqualToString:@"subtree"])
        [_delegate producer:self didPopulate:[msg[@"id"] integerValue]
                   children:[PortholeMenuNode nodesFromArray:msg[@"children"]]];
}
- (void)deliverEnd {
    [_appActions release];
    _appActions = nil;
    _revision = 0;
    _presented = NO;
    _guestMacTextEditingActive = NO;
    _guestMacKeymapActive = NO;
    [_delegate producerDidEnd:self];
    if (!_stopped && _path && (_revisioned || ++_attempts <= 90))
        [self performSelector:@selector(start) withObject:nil afterDelay:1];
}

- (void)openNode:(NSInteger)nodeId   { [self writeJSON:@{@"t": @"open",   @"id": @(nodeId)}]; }
- (void)openNode:(NSInteger)nodeId backingPopupRoot:(NSInteger)rootId {
    [self writeJSON:@{@"t": @"open", @"id": @(nodeId), @"popupRoot": @(rootId)}];
}

- (void)closeBackingPopup { [self writeJSON:@{@"t": @"close-popup"}]; }

- (void)invokeNode:(NSInteger)nodeId {
    if (_revision) [self writeJSON:@{@"t":@"invoke", @"id":@(nodeId), @"revision":@(_revision)}];
    else [self writeJSON:@{@"t":@"invoke", @"id":@(nodeId)}];
}

- (BOOL)invokeAppAction:(NSString *)action {
    return !_stopped && [_appActions containsObject:action] &&
        [self writeJSON:@{@"t": @"action", @"action": action}];
}

- (void)stop {
    _stopped = YES;
    _guestMacKeymapActive = NO;
    _guestMacTextEditingActive = NO;
    [NSObject cancelPreviousPerformRequestsWithTarget:self];
    [_writeLock lock];
    if (_fd >= 0) shutdown(_fd, SHUT_RDWR);
    [_writeLock unlock];
}

- (void)dealloc { [_path release]; [_reader release]; [_writeLock release]; [_appActions release]; [super dealloc]; }
@end
