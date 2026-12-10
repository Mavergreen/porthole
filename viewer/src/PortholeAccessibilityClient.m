#import "PortholeAccessibilityClient.h"
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <mach/mach_time.h>
#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <pthread.h>
#include <signal.h>
#include <string.h>
#include <unistd.h>

static const double PortholeStallMilliseconds = 100;
static const NSUInteger PortholeStatsWindow = 1024;   // recent questions kept for median and p95
static const NSUInteger PortholeMaxLine = 4 * 1024 * 1024;
static const NSTimeInterval PortholeSendTimeout = 2.0;    // -send:reply:, by the client's clock
// A background fetch: the service answers what it gathered by its own 2 s deadline (BATCH_DEADLINE),
// which lands a little after 2 s, so it is waited for a second longer.
static const NSTimeInterval PortholeBackgroundTimeout = 3.0;
static const NSTimeInterval PortholeSweepInterval = 0.1;  // how often a waiting send checks it

static NSTimeInterval PortholeMonotonicNow(void) {
    static mach_timebase_info_data_t tb;
    if (!tb.denom) mach_timebase_info(&tb);
    return (double)mach_absolute_time() * tb.numer / tb.denom / 1e9;
}

// The same bar as the camera and audio sockets: a socket, ours, and closed to everyone else.
static BOOL PortholeSocketIsPrivate(NSString *path) {
    struct stat info;
    return path.length && !lstat(path.fileSystemRepresentation, &info) && S_ISSOCK(info.st_mode) &&
        info.st_uid == getuid() && !(info.st_mode & 0077);
}

// One request waiting for its reply. The client's queue owns it until it is answered.
@interface PortholePendingReply : NSObject {
@public
    NSInteger _id;
    void (^_reply)(NSDictionary *);   // runs on the main queue
    NSTimeInterval _deadline;          // clock time
    NSDictionary *_result;             // nil: failed, or timed out
}
@end
@implementation PortholePendingReply
- (void)dealloc {
    [_reply release];
    [_result release];
    [super dealloc];
}
@end

// What a main-queue drain holds instead of the client, so one queued just before the client goes
// away finds nil rather than a freed object. Main thread only.
@interface PortholeClientLink : NSObject {
@public
    PortholeAccessibilityClient *_client;   // unretained: the client clears it in dealloc
}
@end
@implementation PortholeClientLink
@end

@implementation PortholeAccessibilityClient {
    NSString *_path;
    dispatch_queue_t _queue;            // owns everything below, down to _sweeping
    int _fd;
    dispatch_source_t _reader;
    dispatch_source_t _writer;          // resumed only while _outbox holds bytes
    BOOL _writing;
    NSMutableData *_buffer;
    NSMutableData *_outbox;
    NSInteger _nextId;
    BOOL _dialed;                       // connected once already: a later dial is a redial
    NSMutableDictionary *_pending;      // @(id) -> PortholePendingReply
    dispatch_source_t _sweeper;         // times out -send:reply:s
    BOOL _sweeping;
    pthread_mutex_t _inboxLock;         // guards _inbox and _drainScheduled, from either side
    NSMutableArray *_inbox;             // events and answered sends, in arrival order
    BOOL _drainScheduled;
    PortholeClientLink *_link;
    // The main thread's, from here down.
    NSMutableArray *_held;              // drained but not yet delivered: a request is open
    NSUInteger _questionDepth;
    NSTimeInterval _questionStart;      // real time
    NSMutableArray *_recentMilliseconds;
    NSUInteger _questions;
    NSUInteger _stalls;
    double _worstMilliseconds;
    NSTimeInterval _requestStart;       // real time; 0 when no AppKit request is open
    NSUInteger _requests;
    double _worstRequestMilliseconds;
    CFRunLoopObserverRef _turnObserver;
    dispatch_source_t _statsSignal;
}
@synthesize eventHandler = _eventHandler, clock = _clock;

- (instancetype)initCommon {
    if ((self = [super init])) {
        _fd = -1;
        _queue = dispatch_queue_create("org.mavergreen.porthole.accessibility", DISPATCH_QUEUE_SERIAL);
        _buffer = [[NSMutableData alloc] init];
        _outbox = [[NSMutableData alloc] init];
        _pending = [[NSMutableDictionary alloc] init];
        pthread_mutex_init(&_inboxLock, NULL);
        _inbox = [[NSMutableArray alloc] init];
        _link = [[PortholeClientLink alloc] init];
        _link->_client = self;
        _held = [[NSMutableArray alloc] init];
        _recentMilliseconds = [[NSMutableArray alloc] init];
        _clock = [^NSTimeInterval { return PortholeMonotonicNow(); } copy];
        // Queue blocks never retain the client: dealloc waits for the queue, then cancels these.
        __block PortholeAccessibilityClient *client = self;
        _sweeper = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _queue);
        dispatch_source_set_timer(_sweeper, DISPATCH_TIME_FOREVER, 0, 0);
        dispatch_source_set_event_handler(_sweeper, ^{ @autoreleasepool { [client sweep]; } });
        dispatch_resume(_sweeper);
    }
    return self;
}
- (instancetype)initWithSocketPath:(NSString *)path {
    if ((self = [self initCommon])) _path = [path copy];
    return self;
}
- (instancetype)initWithFileDescriptor:(int)fd {
    if ((self = [self initCommon])) [self adopt:fd];
    return self;
}
- (void)dealloc {
    __block PortholeAccessibilityClient *client = self;
    __block NSArray *unanswered = nil;
    dispatch_sync(_queue, ^{ @autoreleasepool { unanswered = [client tearDown]; } });
    [unanswered release];   // here, so what their reply blocks hold is let go on the main thread
    _link->_client = nil;
    [_link release];
    if (_statsSignal) { dispatch_source_cancel(_statsSignal); dispatch_release(_statsSignal); }
    if (_turnObserver) { CFRunLoopObserverInvalidate(_turnObserver); CFRelease(_turnObserver); }
    dispatch_release(_queue);
    pthread_mutex_destroy(&_inboxLock);
    [_path release];
    [_buffer release];
    [_outbox release];
    [_pending release];
    [_inbox release];
    [_held release];
    [_recentMilliseconds release];
    [_eventHandler release];
    [_clock release];
    [super dealloc];
}

// On the queue: stop everything without answering anyone, since the client is going away. Returns
// the sends still waiting, retained, for the caller to let go.
- (NSArray *)tearDown {
    dispatch_source_cancel(_sweeper);
    dispatch_release(_sweeper);
    _sweeper = NULL;
    [self disconnectAnswering:NO];
    NSArray *unanswered = [[_pending allValues] retain];
    [_pending removeAllObjects];
    return unanswered;
}

// --- the socket, all on the queue ---

- (void)adopt:(int)fd {
    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
    fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK);
    _fd = fd;
    [_buffer setLength:0];
    [_outbox setLength:0];
    __block PortholeAccessibilityClient *client = self;
    __block int watching = 2;   // the fd closes once neither source watches it
    _reader = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)fd, 0, _queue);
    dispatch_source_set_event_handler(_reader, ^{ @autoreleasepool { [client readSome]; } });
    dispatch_source_set_cancel_handler(_reader, ^{ if (!--watching) close(fd); });
    _writer = dispatch_source_create(DISPATCH_SOURCE_TYPE_WRITE, (uintptr_t)fd, 0, _queue);
    dispatch_source_set_event_handler(_writer, ^{ @autoreleasepool { [client flushOutbox]; } });
    dispatch_source_set_cancel_handler(_writer, ^{ if (!--watching) close(fd); });
    _writing = NO;
    dispatch_resume(_reader);
}

- (BOOL)connectIfNeeded {
    if (_fd >= 0) return YES;
    if (!PortholeSocketIsPrivate(_path)) return NO;
    struct sockaddr_un address;
    memset(&address, 0, sizeof(address));
    address.sun_family = AF_UNIX;
    if (strlen(_path.fileSystemRepresentation) >= sizeof(address.sun_path)) return NO;
    strncpy(address.sun_path, _path.fileSystemRepresentation, sizeof(address.sun_path) - 1);
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return NO;
    if (connect(fd, (struct sockaddr *)&address, sizeof(address)) != 0) { close(fd); return NO; }
    [self adopt:fd];
    // What the service pushed while nobody was connected is lost: say so, ahead of anything the
    // new connection answers.
    if (_dialed) [self post:@[@{@"event": @"reset"}]];
    _dialed = YES;
    return YES;
}

// Everything still waiting on a closed connection answers nil, in the order it was asked.
- (void)disconnectAnswering:(BOOL)answer {
    if (_fd >= 0) {
        dispatch_source_cancel(_reader);   // the cancel handlers close the fd
        dispatch_release(_reader);
        _reader = NULL;
        dispatch_source_cancel(_writer);
        if (!_writing) dispatch_resume(_writer);   // a suspended source never finishes cancelling
        dispatch_release(_writer);
        _writer = NULL;
        _writing = NO;
        _fd = -1;
        [_buffer setLength:0];
        [_outbox setLength:0];
    }
    if (!answer) return;
    for (NSNumber *key in [[_pending allKeys] sortedArrayUsingSelector:@selector(compare:)])
        [self finish:_pending[key] with:nil];
}

// Reads what is waiting. NO when the socket closed or broke: take its lines, then disconnect.
- (BOOL)readAvailable {
    char chunk[16384];
    for (;;) {
        ssize_t n = read(_fd, chunk, sizeof(chunk));
        if (n > 0) {
            [_buffer appendBytes:chunk length:(NSUInteger)n];
            if (_buffer.length > PortholeMaxLine) return NO;
            continue;
        }
        if (n < 0 && errno == EINTR) continue;
        return n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK);
    }
}

- (void)readSome {
    if (_fd < 0) return;
    BOOL open = [self readAvailable];
    [self takeLines];
    if (!open) [self disconnectAnswering:YES];
}

// Every complete line in the buffer: events go to the main queue, a reply answers its request,
// and a reply nobody waits for any more (timed out) is dropped.
- (void)takeLines {
    NSMutableArray *arrived = [NSMutableArray array];
    const char *bytes = _buffer.bytes;
    NSUInteger start = 0;
    for (NSUInteger i = 0; i < _buffer.length; i++) {
        if (bytes[i] != '\n') continue;
        NSData *line = [NSData dataWithBytesNoCopy:(void *)(bytes + start) length:i - start freeWhenDone:NO];
        start = i + 1;
        NSDictionary *message = [NSJSONSerialization JSONObjectWithData:line options:0 error:NULL];
        if (![message isKindOfClass:[NSDictionary class]]) continue;
        if ([message[@"event"] isKindOfClass:[NSString class]]) { [arrived addObject:message]; continue; }
        id key = message[@"id"];
        PortholePendingReply *pending = [key isKindOfClass:[NSNumber class]] ? _pending[key] : nil;
        if (!pending) continue;
        // An error answers nil.
        [arrived addObject:[self finish:pending with:message[@"error"] ? nil : message posting:NO]];
    }
    if (start) [_buffer replaceBytesInRange:NSMakeRange(0, start) withBytes:NULL length:0];
    [self post:arrived];
}

- (void)finish:(PortholePendingReply *)pending with:(NSDictionary *)reply {
    [self finish:pending with:reply posting:YES];
}

// Takes `pending` off the waiting list with its answer, which goes to the main queue now
// (posting) or is returned for the caller to post in order.
- (id)finish:(PortholePendingReply *)pending with:(NSDictionary *)reply posting:(BOOL)posting {
    [[pending retain] autorelease];
    [_pending removeObjectForKey:@(pending->_id)];
    pending->_result = [reply retain];
    if (posting) [self post:@[pending]];
    return pending;
}

- (void)enqueueLine:(NSData *)line {
    [_outbox appendData:line];
    // A service that stopped reading for this long has stopped: start over.
    if (_outbox.length > PortholeMaxLine) { [self disconnectAnswering:YES]; return; }
    [self flushOutbox];
}

- (void)flushOutbox {
    if (_fd < 0) return;
    NSUInteger offset = 0;
    while (offset < _outbox.length) {
        ssize_t written = write(_fd, (const char *)_outbox.bytes + offset, _outbox.length - offset);
        if (written > 0) { offset += (NSUInteger)written; continue; }
        if (written < 0 && errno == EINTR) continue;
        if (written < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) break;
        [self disconnectAnswering:YES];
        return;
    }
    if (offset) [_outbox replaceBytesInRange:NSMakeRange(0, offset) withBytes:NULL length:0];
    BOOL want = _outbox.length > 0;
    if (want == _writing) return;
    _writing = want;
    if (want) dispatch_resume(_writer);
    else dispatch_suspend(_writer);
}

// Dials if need be, numbers the request, and queues its line.
- (void)ask:(PortholePendingReply *)pending body:(NSDictionary *)body {
    if (![self connectIfNeeded]) { [self finish:pending with:nil]; return; }
    NSMutableDictionary *message = [[body mutableCopy] autorelease];
    message[@"id"] = @(pending->_id = ++_nextId);
    NSMutableData *line = [[[NSJSONSerialization dataWithJSONObject:message options:0 error:NULL] mutableCopy] autorelease];
    if (!line) { [self finish:pending with:nil]; return; }
    [line appendBytes:"\n" length:1];
    _pending[@(pending->_id)] = pending;
    if (!_sweeping) {
        _sweeping = YES;
        uint64_t interval = (uint64_t)(PortholeSweepInterval * NSEC_PER_SEC);
        dispatch_source_set_timer(_sweeper, dispatch_time(DISPATCH_TIME_NOW, (int64_t)interval), interval, interval / 2);
    }
    [self enqueueLine:line];
}

// Sends past their deadline answer nil, oldest first. Idle once none wait.
- (void)sweep {
    NSTimeInterval now = self.clock();
    BOOL waiting = NO;
    for (NSNumber *key in [[_pending allKeys] sortedArrayUsingSelector:@selector(compare:)]) {
        PortholePendingReply *pending = _pending[key];
        if (now >= pending->_deadline) [self finish:pending with:nil];
        else waiting = YES;
    }
    if (waiting) return;
    _sweeping = NO;
    dispatch_source_set_timer(_sweeper, DISPATCH_TIME_FOREVER, 0, 0);
}

// --- handing over to the main queue ---

// Queues `items` (events and answered sends) for the main queue, with one drain at most waiting.
- (void)post:(NSArray *)items { [self post:items evenIfEmpty:NO]; }

- (void)post:(NSArray *)items evenIfEmpty:(BOOL)evenIfEmpty {
    pthread_mutex_lock(&_inboxLock);
    [_inbox addObjectsFromArray:items];
    BOOL schedule = !_drainScheduled && (_inbox.count || evenIfEmpty);
    if (schedule) _drainScheduled = YES;
    pthread_mutex_unlock(&_inboxLock);
    if (!schedule) return;
    PortholeClientLink *link = _link;
    dispatch_async(dispatch_get_main_queue(), ^{ [link->_client drain]; });
}

// On the main queue: everything that arrived, in order. Runs of events go to eventHandler as one
// array each; a send's reply block runs in its place among them.
- (void)drain {
    pthread_mutex_lock(&_inboxLock);
    NSArray *arrived = [_inbox autorelease];
    _inbox = [[NSMutableArray alloc] init];
    _drainScheduled = NO;
    pthread_mutex_unlock(&_inboxLock);
    [_held addObjectsFromArray:arrived];
    if (_questionDepth || !_held.count) return;
    [[self retain] autorelease];   // a reply block may let the client go
    NSArray *items = [[_held copy] autorelease];
    [_held removeAllObjects];
    void (^handler)(NSArray *) = self.eventHandler;
    NSMutableArray *events = [NSMutableArray array];
    for (id item in items) {
        if (![item isKindOfClass:[PortholePendingReply class]]) { [events addObject:item]; continue; }
        if (events.count && handler) handler([[events copy] autorelease]);
        [events removeAllObjects];
        PortholePendingReply *pending = item;
        if (!pending->_reply) continue;
        pending->_reply(pending->_result);
        // Let go here, so what the block holds is never freed off the main thread.
        [pending->_reply release];
        pending->_reply = nil;
    }
    if (events.count && handler) handler([[events copy] autorelease]);
}

// --- asking ---

- (void)send:(NSDictionary *)body reply:(void (^)(NSDictionary *reply))reply {
    PortholePendingReply *pending = [[[PortholePendingReply alloc] init] autorelease];
    pending->_reply = [reply copy];
    NSDictionary *message = [[body copy] autorelease];
    NSTimeInterval timeout = [@[@"subtree", @"extents", @"provisional", @"snapshot"] containsObject:body[@"op"] ?: @""]
        ? PortholeBackgroundTimeout : PortholeSendTimeout;
    __block PortholeAccessibilityClient *client = self;
    dispatch_async(_queue, ^{
        @autoreleasepool {
            pending->_deadline = client.clock() + timeout;
            [client ask:pending body:message];
        }
    });
}

- (void)waitForQueue { dispatch_sync(_queue, ^{}); }

// --- AppKit requests ---

- (void)beginRequest {
    if (_questionDepth++) return;
    _questionStart = PortholeMonotonicNow();
    if (!_requestStart) [self beginRequestAt:_questionStart];
}

- (void)endRequest {
    if (!_questionDepth || --_questionDepth) return;
    [self recordQuestion:(PortholeMonotonicNow() - _questionStart) * 1000];
    if (_held.count) [self post:@[] evenIfEmpty:YES];   // what arrived during it
}

// --- measurement ---

// The stall unit is one AppKit request: AppKit answers a remote accessibility request in one
// turn of the main run loop, calling in here as often as it likes, so every question asked
// before the loop turns again belongs to it. The request ends when the loop next turns.
static void PortholeRunLoopTurned(CFRunLoopObserverRef observer, CFRunLoopActivity activity, void *info) {
    (void)observer; (void)activity;
    [(PortholeAccessibilityClient *)info closeRequest];
}

- (void)beginRequestAt:(NSTimeInterval)start {
    _requestStart = start;
    if (_turnObserver) return;
    CFRunLoopObserverContext context = { 0, self, NULL, NULL, NULL };   // unretained: dealloc invalidates
    _turnObserver = CFRunLoopObserverCreate(NULL, kCFRunLoopBeforeTimers | kCFRunLoopBeforeWaiting | kCFRunLoopExit,
                                            YES, 0, PortholeRunLoopTurned, &context);
    CFRunLoopAddObserver(CFRunLoopGetMain(), _turnObserver, kCFRunLoopCommonModes);
}

- (void)closeRequest {
    if (!_requestStart || _questionDepth) return;
    double milliseconds = (PortholeMonotonicNow() - _requestStart) * 1000;
    _requestStart = 0;
    _requests++;
    if (milliseconds > PortholeStallMilliseconds) _stalls++;
    if (milliseconds > _worstRequestMilliseconds) _worstRequestMilliseconds = milliseconds;
}

- (void)recordQuestion:(double)milliseconds {
    _questions++;
    if (milliseconds > _worstMilliseconds) _worstMilliseconds = milliseconds;
    if (_recentMilliseconds.count == PortholeStatsWindow) [_recentMilliseconds removeObjectAtIndex:0];
    [_recentMilliseconds addObject:@(milliseconds)];
}

- (NSDictionary *)statsCounts {
    [self closeRequest];   // asked between requests (a signal), or right after one in a test
    NSArray *sorted = [_recentMilliseconds sortedArrayUsingSelector:@selector(compare:)];
    double median = 0, p95 = 0;
    if (sorted.count) {
        median = [sorted[(sorted.count - 1) / 2] doubleValue];
        p95 = [sorted[(NSUInteger)ceil(sorted.count * 0.95) - 1] doubleValue];
    }
    return @{@"count": @(_questions), @"median_ms": @(median), @"p95_ms": @(p95), @"worst_ms": @(_worstMilliseconds),
             @"requests": @(_requests), @"worst_request_ms": @(_worstRequestMilliseconds), @"stalls": @(_stalls)};
}

- (NSString *)statsSummary {
    NSDictionary *c = [self statsCounts];
    return [NSString stringWithFormat:@"count %lu median %.1fms p95 %.1fms worst %.1fms requests %lu worst %.1fms stalls>100ms %lu",
            [c[@"count"] unsignedLongValue], [c[@"median_ms"] doubleValue], [c[@"p95_ms"] doubleValue],
            [c[@"worst_ms"] doubleValue], [c[@"requests"] unsignedLongValue], [c[@"worst_request_ms"] doubleValue],
            [c[@"stalls"] unsignedLongValue]];
}

- (void)logStatsOnSignal:(int)signo to:(void (^)(NSString *line))log {
    if (_statsSignal) return;
    signal(signo, SIG_IGN);   // the dispatch source still sees it
    __block PortholeAccessibilityClient *client = self;   // unretained: dealloc cancels
    void (^handler)(NSString *) = [[log copy] autorelease];
    _statsSignal = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, (uintptr_t)signo, 0, dispatch_get_main_queue());
    dispatch_source_set_event_handler(_statsSignal, ^{
        handler([@"[A11Y] " stringByAppendingString:[client statsSummary]]);
    });
    dispatch_resume(_statsSignal);
}
@end
