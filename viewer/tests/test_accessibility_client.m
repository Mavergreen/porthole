#import <Foundation/Foundation.h>
#import "PortholeAccessibilityClient.h"
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <string.h>
#include <mach/mach_time.h>
#include <pthread.h>
#include <unistd.h>
#include <assert.h>
#include <errno.h>
#include <signal.h>
#include <stdio.h>
#include <sys/ioctl.h>

static double now(void) {
    static mach_timebase_info_data_t tb;
    if (!tb.denom) mach_timebase_info(&tb);
    return (double)mach_absolute_time() * tb.numer / tb.denom / 1e9;
}

static void writeLine(int fd, NSDictionary *obj) {
    NSMutableData *d = [[[NSJSONSerialization dataWithJSONObject:obj options:0 error:NULL] mutableCopy] autorelease];
    [d appendBytes:"\n" length:1];
    write(fd, d.bytes, d.length);
}

// Every complete request line waiting on the fake server's side, without blocking.
static NSArray *pendingRequests(int fd) {
    NSMutableArray *out = [NSMutableArray array];
    char buf[65536];
    ssize_t n = recv(fd, buf, sizeof(buf), MSG_DONTWAIT);
    if (n <= 0) return out;
    NSString *text = [[[NSString alloc] initWithBytes:buf length:n encoding:NSUTF8StringEncoding] autorelease];
    for (NSString *line in [text componentsSeparatedByString:@"\n"])
        if (line.length)
            [out addObject:[NSJSONSerialization JSONObjectWithData:[line dataUsingEncoding:NSUTF8StringEncoding]
                                                           options:0 error:NULL]];
    return out;
}

// One blocking request line from the fake server's side.
static NSDictionary *readRequest(int fd) {
    NSMutableData *line = [NSMutableData data];
    char c;
    while (read(fd, &c, 1) == 1 && c != '\n') [line appendBytes:&c length:1];
    return [NSJSONSerialization JSONObjectWithData:line options:0 error:NULL];
}

static void pump(double seconds) {
    [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:seconds]];
}

static BOOL waitFor(BOOL (^done)(void), double seconds) {
    for (double end = now() + seconds; now() < end && !done();) pump(0.005);
    return done();
}

// A fake service on a background thread: answers each request through `answer`.
typedef void (^Answer)(int fd, NSDictionary *request);
@interface FakeService : NSObject
- (instancetype)initWithFD:(int)fd answer:(Answer)answer;
@end
@implementation FakeService {
    int _fd;
    Answer _answer;
}
- (instancetype)initWithFD:(int)fd answer:(Answer)answer {
    if ((self = [super init])) {
        _fd = fd;
        _answer = [answer copy];
        [NSThread detachNewThreadSelector:@selector(serve) toTarget:self withObject:nil];
    }
    return self;
}
- (void)serve {
    @autoreleasepool {
        NSDictionary *request;
        while ((request = readRequest(_fd))) _answer(_fd, request);
    }
}
- (void)dealloc { [_answer release]; [super dealloc]; }
@end

static PortholeAccessibilityClient *clientOn(int sv[2]) {
    assert(socketpair(AF_UNIX, SOCK_STREAM, 0, sv) == 0);
    return [[[PortholeAccessibilityClient alloc] initWithFileDescriptor:sv[1]] autorelease];
}

// What arrives while AppKit's request is being answered waits until it is done, in order.
static void test_event_during_request_delivered_after(void) {
    int sv[2];
    PortholeAccessibilityClient *client = clientOn(sv);
    NSMutableArray *events = [NSMutableArray array];
    client.eventHandler = ^(NSArray *batch) { [events addObjectsFromArray:batch]; };
    FakeService *service = [[[FakeService alloc] initWithFD:sv[0] answer:^(int fd, NSDictionary *r) {
        writeLine(fd, @{@"event": @"focus", @"ref": @"during"});
        writeLine(fd, @{@"id": r[@"id"], @"ok": @YES});
    }] autorelease];
    (void)service;
    __block BOOL pressed = NO;
    [client beginRequest];
    [client send:@{@"op": @"press", @"ref": @"b"} reply:^(NSDictionary *reply) {
        pressed = [reply[@"ok"] isEqual:@YES];
        [events addObject:@{@"ref": @"reply"}];
    }];
    pump(0.05);
    assert(events.count == 0 && !pressed);
    [client endRequest];
    pump(0.05);
    assert(events.count == 2 && [events[0][@"ref"] isEqual:@"during"] && pressed);
    [events removeObjectAtIndex:1];

    // Between questions, events arrive on their own.
    writeLine(sv[0], @{@"event": @"caret", @"ref": @"idle"});
    for (int i = 0; i < 40 && events.count < 2; i++) pump(0.01);
    assert(events.count == 2 && [events[1][@"ref"] isEqual:@"idle"]);
    close(sv[0]);
}

static void test_stats_summary_counts_stalls(void) {
    int sv[2];
    PortholeAccessibilityClient *client = clientOn(sv);
    assert([[client statsSummary] hasPrefix:@"count 0 "]);
    [client beginRequest];
    [client beginRequest];   // nested: still one question
    [client endRequest];
    [client endRequest];
    [client beginRequest];
    usleep(120000);
    [client endRequest];
    NSString *summary = [client statsSummary];
    assert([summary hasPrefix:@"count 2 median "]);
    assert([summary rangeOfString:@" p95 "].location != NSNotFound);
    double median, p95, worst;
    int count, stalls;
    double request;
    int requests;
    assert(sscanf(summary.UTF8String, "count %d median %lfms p95 %lfms worst %lfms requests %d worst %lfms stalls>100ms %d",
                  &count, &median, &p95, &worst, &requests, &request, &stalls) == 7);
    assert(worst >= 120 && worst < 200 && median <= worst && p95 <= worst);
    assert([summary hasSuffix:@"ms stalls>100ms 1"]);
    close(sv[0]);
}

static int listenAt(NSString *path) {
    unlink(path.fileSystemRepresentation);
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    struct sockaddr_un a;
    memset(&a, 0, sizeof(a));
    a.sun_family = AF_UNIX;
    strncpy(a.sun_path, path.fileSystemRepresentation, sizeof(a.sun_path) - 1);
    assert(bind(fd, (struct sockaddr *)&a, sizeof(a)) == 0 && listen(fd, 4) == 0);
    return fd;
}

static void test_dials_only_a_private_socket_and_redials_after_close(void) {
    NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:
        [NSString stringWithFormat:@"a11y-test-%d.sock", getpid()]];
    int listener = listenAt(path);
    chmod(path.fileSystemRepresentation, 0666);
    PortholeAccessibilityClient *client = [[[PortholeAccessibilityClient alloc] initWithSocketPath:path] autorelease];
    __block int accepted = 0;
    // Each connection answers one request, then closes.
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        int conn;
        while ((conn = accept(listener, NULL, NULL)) >= 0) {
            accepted++;
            NSDictionary *r = readRequest(conn);
            if (r) writeLine(conn, @{@"id": r[@"id"], @"ok": @YES});
            close(conn);
        }
    });
    NSMutableArray *replies = [NSMutableArray array];
    void (^note)(NSDictionary *) = ^(NSDictionary *reply) { [replies addObject:reply ?: (id)[NSNull null]]; };
    [client send:@{@"op": @"focus"} reply:note];   // open to others: never dialed
    assert(waitFor(^BOOL { return replies.count == 1; }, 1.0));
    assert(replies[0] == [NSNull null] && accepted == 0);
    chmod(path.fileSystemRepresentation, 0600);
    [client send:@{@"op": @"press", @"ref": @"a"} reply:note];
    assert(waitFor(^BOOL { return replies.count == 2; }, 1.0));
    assert([replies[1][@"ok"] isEqual:@YES]);
    pump(0.05);   // the closed socket is noticed
    [client send:@{@"op": @"press", @"ref": @"a"} reply:note];
    assert(waitFor(^BOOL { return replies.count == 3; }, 1.0));
    assert([replies[2][@"ok"] isEqual:@YES]);
    assert(accepted == 2);
    close(listener);
    unlink(path.fileSystemRepresentation);
}

// The summary is in the log on demand: a signal to the viewer logs it, and doesn't kill it.
static void test_signal_logs_stats_summary(void) {
    int sv[2];
    assert(socketpair(AF_UNIX, SOCK_STREAM, 0, sv) == 0);
    PortholeAccessibilityClient *client = [[PortholeAccessibilityClient alloc] initWithFileDescriptor:sv[1]];
    __block NSMutableArray *logged = [NSMutableArray array];
    [client logStatsOnSignal:SIGUSR2 to:^(NSString *line) { [logged addObject:line]; }];
    pump(0.05);
    assert(logged.count == 0);
    kill(getpid(), SIGUSR2);
    pump(0.2);
    assert(logged.count == 1);
    assert([logged[0] isEqualToString:[@"[A11Y] " stringByAppendingString:[client statsSummary]]]);
    [client release];   // stops listening: the signal goes back to being ignored, not delivered
    kill(getpid(), SIGUSR2);
    pump(0.1);
    assert(logged.count == 1);
    close(sv[0]);
}

// The stall unit is one AppKit request: every question asked before the main run loop turns
// again, nested or one after another. Two 60 ms questions in one turn are one 120 ms stall.
static void test_one_run_loop_turn_of_questions_is_one_request(void) {
    int sv[2];
    PortholeAccessibilityClient *client = clientOn(sv);
    pump(0.01);
    [client beginRequest]; usleep(60000); [client endRequest];
    [client beginRequest]; usleep(60000); [client endRequest];
    pump(0.05);
    [client beginRequest]; usleep(60000); [client endRequest];
    pump(0.05);
    double median, p95, worst, request;
    int count, requests, stalls;
    assert(sscanf([client statsSummary].UTF8String,
                  "count %d median %lfms p95 %lfms worst %lfms requests %d worst %lfms stalls>100ms %d",
                  &count, &median, &p95, &worst, &requests, &request, &stalls) == 7);
    assert(count == 3 && requests == 2 && stalls == 1);
    assert(worst < 100 && request >= 120 && request < 200);
    close(sv[0]);
}

// --- the asynchronous path ---

static void test_send_never_blocks_main(void) {
    int sv[2];
    PortholeAccessibilityClient *client = clientOn(sv);
    // A blocked write would never return, so any bound catches one; the wall clock is what blocking
    // costs, and a bound in milliseconds only measured the machine's load (ctest -j4).
    double start = now();
    [client send:@{@"op": @"focus"} reply:^(NSDictionary *reply) { (void)reply; }];
    assert(now() - start < 0.25);
    // Not even when the service has stopped reading and the kernel won't take more.
    char junk[4096];
    memset(junk, ' ', sizeof(junk));
    usleep(10000);
    while (write(sv[1], junk, sizeof(junk)) > 0) {}
    start = now();
    for (int i = 0; i < 20; i++) [client send:@{@"op": @"focus"} reply:^(NSDictionary *reply) { (void)reply; }];
    assert(now() - start < 0.5);
    close(sv[0]);
}

static void test_reply_on_main_queue(void) {
    int sv[2];
    PortholeAccessibilityClient *client = clientOn(sv);
    FakeService *service = [[[FakeService alloc] initWithFD:sv[0] answer:^(int fd, NSDictionary *r) {
        if ([r[@"ref"] isEqual:@"broken"]) writeLine(fd, @{@"id": r[@"id"], @"error": @"no such op"});
        else writeLine(fd, @{@"id": r[@"id"], @"element": @{@"ref": r[@"ref"], @"label": @"Name"}});
    }] autorelease];
    (void)service;
    __block int answered = 0;
    __block BOOL onMain = YES;
    __block NSDictionary *got = nil;
    __block BOOL errorWasNil = NO;
    [client send:@{@"op": @"element", @"ref": @"e"} reply:^(NSDictionary *reply) {
        onMain = onMain && [NSThread isMainThread];
        got = [reply retain];
        answered++;
    }];
    [client send:@{@"op": @"element", @"ref": @"broken"} reply:^(NSDictionary *reply) {
        onMain = onMain && [NSThread isMainThread];
        errorWasNil = reply == nil;
        answered++;
    }];
    assert(waitFor(^BOOL { return answered == 2; }, 1.0));
    assert(onMain && errorWasNil);
    assert([got[@"element"][@"label"] isEqual:@"Name"]);
    [got release];
    close(sv[0]);
}

// A flood of events reaches the main queue in a batch or two, not one dispatch per event.
static void test_events_delivered_in_batches(void) {
    int sv[2];
    PortholeAccessibilityClient *client = clientOn(sv);
    int big = 1 << 20;
    setsockopt(sv[0], SOL_SOCKET, SO_SNDBUF, &big, sizeof(big));
    setsockopt(sv[1], SOL_SOCKET, SO_RCVBUF, &big, sizeof(big));
    __block NSUInteger received = 0, calls = 0;
    __block BOOL inOrder = YES;
    client.eventHandler = ^(NSArray *batch) {
        calls++;
        for (NSDictionary *event in batch) inOrder = inOrder && [event[@"n"] unsignedIntegerValue] == received++;
    };
    NSMutableData *flood = [NSMutableData data];
    NSArray *kinds = @[@"children", @"state", @"name", @"window", @"confirm", @"focus", @"caret", @"text"];
    for (NSUInteger i = 0; i < 500; i++) {
        NSData *line = [NSJSONSerialization dataWithJSONObject:@{@"event": kinds[i % kinds.count], @"ref": @"r", @"n": @(i)}
                                                       options:0 error:NULL];
        [flood appendData:line];
        [flood appendBytes:"\n" length:1];
    }
    assert(write(sv[0], flood.bytes, flood.length) == (ssize_t)flood.length);
    // The client's queue reads it all while the main thread is busy, however loaded the machine.
    int unread = 1;
    while (ioctl(sv[1], FIONREAD, &unread) == 0 && unread > 0) usleep(1000);
    [client waitForQueue];
    __block NSUInteger turns = 0;
    CFRunLoopObserverRef counter = CFRunLoopObserverCreateWithHandler(NULL, kCFRunLoopBeforeWaiting, YES, 0,
        ^(CFRunLoopObserverRef o, CFRunLoopActivity a) { (void)o; (void)a; if (received && received < 500) turns++; });
    CFRunLoopAddObserver(CFRunLoopGetMain(), counter, kCFRunLoopCommonModes);
    assert(waitFor(^BOOL { return received == 500; }, 1.0));
    CFRunLoopRemoveObserver(CFRunLoopGetMain(), counter, kCFRunLoopCommonModes);
    CFRelease(counter);
    assert(inOrder);
    assert(calls <= 2 && turns <= 1);
    close(sv[0]);
}

static void test_timeout_replies_nil_after_two_seconds(void) {
    int sv[2];
    PortholeAccessibilityClient *client = clientOn(sv);
    __block NSTimeInterval fake = 100;
    client.clock = ^NSTimeInterval { return fake; };
    __block int answered = 0;
    __block NSDictionary *got = @{};
    [client send:@{@"op": @"element", @"ref": @"w"} reply:^(NSDictionary *reply) { got = reply; answered++; }];
    pump(0.3);
    fake += 1.9;
    pump(0.3);
    assert(answered == 0);
    fake += 0.2;
    assert(waitFor(^BOOL { return answered == 1; }, 1.0));
    assert(got == nil);
    // A late answer for it is dropped.
    NSDictionary *late = pendingRequests(sv[0]).firstObject;
    writeLine(sv[0], @{@"id": late[@"id"], @"ok": @YES});
    pump(0.1);
    assert(answered == 1);
    close(sv[0]);
}

// A background fetch (subtree, extents, provisional) answers what it gathered by the service's
// 2 s deadline, so it lands a little after 2 s: it is waited for 3 s, not dropped at 2.
static void test_background_fetches_wait_three_seconds(void) {
    for (NSString *op in @[@"subtree", @"extents", @"provisional"]) {
        int sv[2];
        PortholeAccessibilityClient *client = clientOn(sv);
        __block NSTimeInterval fake = 100;
        client.clock = ^NSTimeInterval { return fake; };
        __block int answered = 0;
        __block NSDictionary *got = nil;
        void (^note)(NSDictionary *) = ^(NSDictionary *reply) { got = reply; answered++; };
        [client send:@{@"op": op} reply:note];
        pump(0.3);
        fake += 2.5;
        pump(0.3);
        assert(answered == 0);
        NSDictionary *request = pendingRequests(sv[0]).firstObject;
        writeLine(sv[0], @{@"id": request[@"id"], @"records": @[], @"truncated": @YES});
        assert(waitFor(^BOOL { return answered == 1; }, 1.0));
        assert(got != nil);
        [client send:@{@"op": op} reply:note];   // and past 3 s, it is given up on
        pump(0.3);
        fake += 3.1;
        assert(waitFor(^BOOL { return answered == 2; }, 1.0));
        assert(got == nil);
        close(sv[0]);
    }
}

// When the service's socket closes, everything still waiting answers nil in the order it was
// asked; the next send dials again and is answered.
static void test_reconnect_after_close_keeps_pending_order(void) {
    NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:
        [NSString stringWithFormat:@"a11y-async-%d.sock", getpid()]];
    int listener = listenAt(path);
    chmod(path.fileSystemRepresentation, 0600);
    PortholeAccessibilityClient *client = [[[PortholeAccessibilityClient alloc] initWithSocketPath:path] autorelease];
    __block int accepted = 0;
    // The first connection reads three requests and closes unanswered; later ones answer.
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        int conn;
        while ((conn = accept(listener, NULL, NULL)) >= 0) {
            if (++accepted == 1) {
                for (int i = 0; i < 3; i++) readRequest(conn);
                close(conn);
                continue;
            }
            NSDictionary *r;
            while ((r = readRequest(conn))) writeLine(conn, @{@"id": r[@"id"], @"ok": r[@"ref"]});
            close(conn);
        }
    });
    NSMutableArray *order = [NSMutableArray array];
    for (NSString *ref in @[@"a", @"b", @"c"])
        [client send:@{@"op": @"press", @"ref": ref} reply:^(NSDictionary *reply) {
            [order addObject:reply ? reply[@"ok"] : [@"nil-" stringByAppendingString:ref]];
        }];
    assert(waitFor(^BOOL { return order.count == 3; }, 1.0));
    assert(([order isEqual:@[@"nil-a", @"nil-b", @"nil-c"]]));
    for (NSString *ref in @[@"d", @"e"])
        [client send:@{@"op": @"press", @"ref": ref} reply:^(NSDictionary *reply) {
            [order addObject:reply ? reply[@"ok"] : [@"nil-" stringByAppendingString:ref]];
        }];
    assert(waitFor(^BOOL { return order.count == 5; }, 1.0));
    assert(([order isEqual:@[@"nil-a", @"nil-b", @"nil-c", @"d", @"e"]]));
    assert(accepted == 2);
    close(listener);
    unlink(path.fileSystemRepresentation);
}

// What the service pushed while the connection was down is lost. A redial says so, as a "reset"
// event ahead of anything the new connection answers; the first dial doesn't.
static void test_redial_reports_a_reset_before_its_first_reply(void) {
    NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:
        [NSString stringWithFormat:@"a11y-reset-%d.sock", getpid()]];
    int listener = listenAt(path);
    chmod(path.fileSystemRepresentation, 0600);
    PortholeAccessibilityClient *client = [[[PortholeAccessibilityClient alloc] initWithSocketPath:path] autorelease];
    // Each connection answers one request, then closes.
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        int conn;
        while ((conn = accept(listener, NULL, NULL)) >= 0) {
            NSDictionary *r = readRequest(conn);
            if (r) writeLine(conn, @{@"id": r[@"id"], @"ok": @YES});
            close(conn);
        }
    });
    NSMutableArray *seen = [NSMutableArray array];
    client.eventHandler = ^(NSArray *events) { for (NSDictionary *e in events) [seen addObject:e[@"event"]]; };
    void (^note)(NSDictionary *) = ^(NSDictionary *reply) { [seen addObject:reply ? @"reply" : @"nil"]; };
    [client send:@{@"op": @"focus"} reply:note];
    assert(waitFor(^BOOL { return seen.count == 1; }, 1.0));
    assert([seen isEqual:@[@"reply"]]);
    pump(0.05);   // the closed socket is noticed
    [client send:@{@"op": @"focus"} reply:note];
    assert(waitFor(^BOOL { return seen.count == 3; }, 1.0));
    assert(([seen isEqual:@[@"reply", @"reset", @"reply"]]));
    close(listener);
    unlink(path.fileSystemRepresentation);
}

// Something a reply block holds: whether it was let go, and on which thread.
static BOOL sentinelFreed, sentinelFreedOnMain;
@interface Sentinel : NSObject
@end
@implementation Sentinel
- (void)dealloc {
    sentinelFreed = YES;
    sentinelFreedOnMain = [NSThread isMainThread];
    [super dealloc];
}
@end

// A client let go with a question on its way never answers it, lets go of what its reply block
// holds on the main thread, and hangs up.
static void test_a_released_client_answers_no_one_and_hangs_up(void) {
    int sv[2];
    assert(socketpair(AF_UNIX, SOCK_STREAM, 0, sv) == 0);
    PortholeAccessibilityClient *client = [[PortholeAccessibilityClient alloc] initWithFileDescriptor:sv[1]];
    __block BOOL answered = NO;
    sentinelFreed = NO;
    @autoreleasepool {
        Sentinel *sentinel = [[[Sentinel alloc] init] autorelease];
        [client send:@{@"op": @"focus"} reply:^(NSDictionary *reply) { (void)reply; answered = YES; [sentinel class]; }];
    }
    assert(readRequest(sv[0]) != nil);   // asked, never answered
    assert(!sentinelFreed);
    [client release];
    assert(sentinelFreed);
    assert(sentinelFreedOnMain);
    pump(0.1);
    assert(!answered);
    char c;
    assert(read(sv[0], &c, 1) == 0);   // hung up
    close(sv[0]);
    printf("  ok test_a_released_client_answers_no_one_and_hangs_up\n");
}

// What the client read just before it was let go is never delivered: the drain it queued finds
// no client.
static void test_a_drain_queued_before_release_finds_no_client(void) {
    int sv[2];
    assert(socketpair(AF_UNIX, SOCK_STREAM, 0, sv) == 0);
    PortholeAccessibilityClient *client = [[PortholeAccessibilityClient alloc] initWithFileDescriptor:sv[1]];
    __block NSUInteger delivered = 0;
    client.eventHandler = ^(NSArray *events) { delivered += events.count; };
    writeLine(sv[0], @{@"event": @"focus", @"ref": @"late"});
    int unread = 1;
    while (ioctl(sv[1], FIONREAD, &unread) == 0 && unread > 0) usleep(1000);
    [client waitForQueue];   // read, and its drain queued on the main queue
    [client release];
    pump(0.1);
    assert(delivered == 0);
    close(sv[0]);
    printf("  ok test_a_drain_queued_before_release_finds_no_client\n");
}

int main(void) {
    @autoreleasepool {
        test_event_during_request_delivered_after();
        test_stats_summary_counts_stalls();
        test_signal_logs_stats_summary();
        test_one_run_loop_turn_of_questions_is_one_request();
        test_dials_only_a_private_socket_and_redials_after_close();
        test_send_never_blocks_main();
        test_reply_on_main_queue();
        test_events_delivered_in_batches();
        test_timeout_replies_nil_after_two_seconds();
        test_background_fetches_wait_three_seconds();
        test_reconnect_after_close_keeps_pending_order();
        test_redial_reports_a_reset_before_its_first_reply();
        test_a_released_client_answers_no_one_and_hangs_up();
        test_a_drain_queued_before_release_finds_no_client();
        printf("accessibility_client: all passed\n");
    }
    return 0;
}
