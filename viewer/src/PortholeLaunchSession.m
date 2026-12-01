#import "PortholeLaunchSession.h"
#include <unistd.h>
#include <signal.h>
#include <poll.h>
#include <errno.h>

@implementation PortholeLaunchSession {
    int _readFD, _writeFD;
    NSTask *_task;
    NSFileHandle *_stderr;
    NSMutableData *_errTail;
    BOOL _finished;
    BOOL _spawned;
    BOOL _started;       // -start ran: the delegate is there to hear a failure
    BOOL _stopPending;   // the launcher stopped before -start; report it then
    NSMutableArray *_held;     // messages read by -holdUntil:, delivered by -start
    NSMutableData *_partial;   // a line -holdUntil: had only begun to read
}
@synthesize delegate = _delegate;

// Answers go down a pipe the launcher may already have closed; a write there must fail, not kill the
// app. (The viewer's main() ignores SIGPIPE too; this covers the session wherever it's used.)
+ (void)initialize { if (self == [PortholeLaunchSession class]) signal(SIGPIPE, SIG_IGN); }

+ (NSDictionary *)messageFromLine:(NSString *)line {
    NSData *d = [line dataUsingEncoding:NSUTF8StringEncoding];
    if (!d.length || ((const char *)d.bytes)[0] != '{') return nil;
    id o = [NSJSONSerialization JSONObjectWithData:d options:0 error:NULL];
    if (![o isKindOfClass:[NSDictionary class]] || ![o[@"t"] isKindOfClass:[NSString class]]) return nil;
    return o;
}

- (instancetype)initWithReadFD:(int)readFD writeFD:(int)writeFD {
    if ((self = [super init])) { _readFD = readFD; _writeFD = writeFD; _errTail = [[NSMutableData alloc] init]; }
    return self;
}

- (instancetype)initWithLauncher:(NSString *)path arguments:(NSArray *)args {
    NSPipe *out = [NSPipe pipe], *in = [NSPipe pipe], *err = [NSPipe pipe];
    if ((self = [self initWithReadFD:[[out fileHandleForReading] fileDescriptor]
                             writeFD:[[in fileHandleForWriting] fileDescriptor]])) {
        _task = [[NSTask alloc] init];
        [_task setLaunchPath:path];
        [_task setArguments:args ?: @[]];
        NSMutableDictionary *env = [[[[NSProcessInfo processInfo] environment] mutableCopy] autorelease];
        env[@"PORTHOLE_PROTOCOL"] = @"1";
        [_task setEnvironment:env];
        [_task setStandardOutput:out]; [_task setStandardInput:in]; [_task setStandardError:err];
        _stderr = [[err fileHandleForReading] retain];
        [out retain]; [in retain];   // keep the fds open for the session's life
    }
    return self;
}

- (void)dealloc { [_task release]; [_stderr release]; [_errTail release]; [_held release]; [_partial release]; [super dealloc]; }

// Split whole lines off the front of buf, handing each launcher message to take.
static void PortholeTakeLines(NSMutableData *buf, void (^take)(NSDictionary *m)) {
    for (;;) {
        const char *b = buf.bytes; NSUInteger len = buf.length, i = 0;
        while (i < len && b[i] != '\n') i++;
        if (i == len) return;
        NSString *line = [[[NSString alloc] initWithBytes:b length:i encoding:NSUTF8StringEncoding] autorelease];
        [buf replaceBytesInRange:NSMakeRange(0, i + 1) withBytes:NULL length:0];
        NSDictionary *m = line ? [PortholeLaunchSession messageFromLine:line] : nil;
        if (m) take(m);
    }
}

// Does this message end a hold, and how? -1: it doesn't (a routine step, progress, anything unknown).
static NSInteger PortholeHoldEndFor(NSDictionary *m) {
    NSString *t = m[@"t"];
    if ([t isEqualToString:@"ready"]) return PortholeHoldReady;
    if ([t isEqualToString:@"step"]) {
        id r = m[@"routine"];
        return [r isKindOfClass:[NSNumber class]] && [r boolValue] ? -1 : PortholeHoldNeedsApp;
    }
    if ([t isEqualToString:@"ask"] || [t isEqualToString:@"error"] || [t isEqualToString:@"prepared"]
        || [t isEqualToString:@"quiet"]) return PortholeHoldNeedsApp;
    return -1;
}

- (PortholeHoldEnd)holdUntil:(NSDate *)deadline {
    [self spawn];
    if (!_held) _held = [[NSMutableArray alloc] init];
    if (!_partial) _partial = [[NSMutableData alloc] init];
    __block NSInteger end = -1;
    for (;;) {
        // Before NSApplication exists, keep host lock/power sources responsive.
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.001]];
        NSTimeInterval left = [deadline timeIntervalSinceNow];
        if (left <= 0) return PortholeHoldDeadline;
        struct pollfd pfd = { _readFD, POLLIN, 0 };
        int r = poll(&pfd, 1, MIN(20, (int)(left * 1000) + 1));
        if (r < 0 && errno == EINTR) continue;
        if (r == 0) continue;
        if (r < 0) return PortholeHoldEnded;
        char chunk[4096];
        ssize_t n = read(_readFD, chunk, sizeof chunk);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return PortholeHoldEnded;
        [_partial appendBytes:chunk length:(NSUInteger)n];
        NSMutableArray *held = _held;
        PortholeTakeLines(_partial, ^(NSDictionary *m) {
            [held addObject:m];
            if (end < 0) end = PortholeHoldEndFor(m);
        });
        if (end >= 0) return (PortholeHoldEnd)end;
    }
}

- (void)deliver:(NSDictionary *)m {
    NSString *t = m[@"t"];
    id<PortholeLaunchSessionDelegate> d = _delegate;
    if ([t isEqualToString:@"step"]) {
        id r = m[@"routine"];
        [d launchSession:self step:m[@"text"] ?: @"" routine:[r isKindOfClass:[NSNumber class]] && [r boolValue]];
    }
    else if ([t isEqualToString:@"progress"]) [d launchSession:self progress:[m[@"fraction"] doubleValue]];
    else if ([t isEqualToString:@"ask"]) [d launchSession:self ask:m[@"id"] text:m[@"text"] ?: @"" choices:m[@"choices"] ?: @[]];
    else if ([t isEqualToString:@"error"]) { _finished = YES; [d launchSession:self failed:m[@"text"] ?: @"" detail:m[@"detail"] ?: @""]; }
    else if ([t isEqualToString:@"ready"]) { _finished = YES; [d launchSession:self readyWithSocket:m[@"socket"] icon:m[@"icon"] ?: @"" image:m[@"image"] ?: @""]; }
    else if ([t isEqualToString:@"prepared"]) { _finished = YES; [d launchSessionPrepared:self]; }
    else if ([t isEqualToString:@"quiet"]) [d launchSessionQuiet:self];
}

- (void)spawn {
    if (_spawned) return;
    _spawned = YES;
    if (_stderr) {
        // A blocking read on its own thread, like stdout's: on 10.9 a readabilityHandler keeps its
        // source firing at EOF even after it is cleared, spinning a core for the app's whole life.
        int efd = [_stderr fileDescriptor];
        [self retain];   // released when stderr ends
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
            char chunk[4096]; ssize_t n;
            while ((n = read(efd, chunk, sizeof chunk)) > 0) @autoreleasepool {
                @synchronized (self) {
                    [_errTail appendBytes:chunk length:(NSUInteger)n];
                    if (_errTail.length > 8192) [_errTail replaceBytesInRange:NSMakeRange(0, _errTail.length - 8192) withBytes:NULL length:0];
                }
            }
            dispatch_async(dispatch_get_main_queue(), ^{ [self release]; });
        });
    }
    if (_task) {
        // Its last lines are already in the pipe when it exits; give the reader a moment to hand
        // them over before calling the silence a failure.
        [self retain];   // released by the termination handler
        [_task setTerminationHandler:^(NSTask *t) {
            (void)t;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                [self stoppedWithoutAWord]; [self release];
            });
        }];
        @try { [_task launch]; }
        @catch (NSException *e) {
            [_task setTerminationHandler:nil];
            [self release];   // the termination handler's retain; it will never run
            @synchronized (self) { [_errTail appendData:[[e reason] ?: @"" dataUsingEncoding:NSUTF8StringEncoding]]; }
            // No child holds the pipes' other ends, so close ours: the readers see EOF, which reports
            // the failure and lets them (and this session) go.
            [[[_task standardOutput] fileHandleForWriting] closeFile];
            [[[_task standardError] fileHandleForWriting] closeFile];
        }
    }
}

- (void)start {
    [self spawn];
    // What a hold read, in order, before anything read from here on.
    NSArray *held = [[_held copy] autorelease];
    [_held release]; _held = nil;
    _started = YES;
    for (NSDictionary *m in held) [self deliver:m];
    if (_stopPending) [self stoppedWithoutAWord];
    int fd = _readFD;
    NSData *seed = [[_partial copy] autorelease] ?: [NSData data];
    [_partial release]; _partial = nil;
    [self retain];   // released when the reader finishes
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSMutableData *buf = [NSMutableData dataWithData:seed]; char chunk[4096]; ssize_t n;
        while ((n = read(fd, chunk, sizeof chunk)) > 0) @autoreleasepool {
            [buf appendBytes:chunk length:(NSUInteger)n];
            PortholeTakeLines(buf, ^(NSDictionary *m) {
                dispatch_async(dispatch_get_main_queue(), ^{ [self deliver:m]; });
            });
        }
        dispatch_async(dispatch_get_main_queue(), ^{ [self stoppedWithoutAWord]; [self release]; });
    });
}

// The launcher's output ended, or the launcher exited (a child it left running may still hold the
// output open), without ready or error: report it with the tail of what it said on stderr.
- (void)stoppedWithoutAWord {
    if (_finished) return;
    // During a hold the launcher can stop before the app delegate exists (AppKit services the main
    // queue before didFinishLaunching): keep the report for -start rather than lose it.
    if (!_started) { _stopPending = YES; return; }
    _finished = YES;
    NSString *tail;
    @synchronized (self) {
        tail = [[[NSString alloc] initWithData:_errTail encoding:NSUTF8StringEncoding] autorelease] ?: @"";
    }
    NSArray *lines = [tail componentsSeparatedByString:@"\n"];
    if (lines.count > 20) lines = [lines subarrayWithRange:NSMakeRange(lines.count - 20, 20)];
    [_delegate launchSession:self failed:@"The app's setup stopped unexpectedly."
                      detail:[lines componentsJoinedByString:@"\n"]];
}

- (void)answer:(NSString *)askId choice:(NSString *)choice {
    NSData *j = [NSJSONSerialization dataWithJSONObject:@{@"t": @"answer", @"id": askId ?: @"", @"choice": choice ?: @""}
                                                options:0 error:NULL];
    NSMutableData *line = [[j mutableCopy] autorelease]; [line appendBytes:"\n" length:1];
    write(_writeFD, line.bytes, line.length);
}
@end
