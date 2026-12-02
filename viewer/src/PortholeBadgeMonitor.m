#import "PortholeBadgeMonitor.h"
#import <CoreFoundation/CoreFoundation.h>
#import <limits.h>
#import <errno.h>
#import <stdlib.h>
#import <math.h>
#import <signal.h>

NSString *PortholeDockBadgeLabel(NSNumber *count) {
    if (!count || [count longLongValue] <= 0) return nil;
    return [count longLongValue] > 999 ? @"999+" : [count stringValue];
}

// Timers retain their targets. Keeping the owner weak allows release without an
// explicit stop to cancel a pending reconnect instead of retaining the monitor.
@interface PortholeBadgeTimerTarget : NSObject
@property(assign) PortholeBadgeMonitor *owner;
- (void)retry:(NSTimer *)timer;
- (void)drainExpired:(NSTimer *)timer;
@end

@interface PortholeBadgeMonitor ()
- (void)launch;
- (void)sessionEnded;
@end
@implementation PortholeBadgeTimerTarget
@synthesize owner;
- (void)retry:(NSTimer *)timer { [owner launch]; }
- (void)drainExpired:(NSTimer *)timer { [owner sessionEnded]; }
@end

// Give EOF a short chance to stop the docker exec process naturally. This finite
// timer owns only the old task, so it cannot keep the monitor alive or reconnect.
@interface PortholeBadgeTaskCleanup : NSObject {
    NSTask *_task;
}
- (id)initWithTask:(NSTask *)task;
- (void)finish:(NSTimer *)timer;
@end
@implementation PortholeBadgeTaskCleanup
- (id)initWithTask:(NSTask *)task {
    if ((self = [super init])) {
        _task = [task retain];
        [NSTimer scheduledTimerWithTimeInterval:.25 target:self selector:@selector(finish:) userInfo:nil repeats:NO];
    }
    return self;
}
- (void)finish:(NSTimer *)timer {
    if ([_task isRunning]) {
        // SIGKILL is the bounded fallback after the stdin EOF grace period.
        kill([_task processIdentifier], SIGKILL);
    }
}
- (void)dealloc { [_task release]; [super dealloc]; }
@end

@implementation PortholeBadgeMonitor {
    NSString *_command;
    NSArray *_arguments;
    NSTask *_task;
    NSFileHandle *_input;
    NSFileHandle *_output;
    NSMutableData *_line;
    NSNumber *_lastCount;
    BOOL _hasCount;
    BOOL _running;
    BOOL _discarding;
    NSTimer *_retryTimer;
    NSTimer *_drainTimer;
    PortholeBadgeTimerTarget *_timerTarget;
}
@synthesize delegate;

- (instancetype)initWithCommand:(NSString *)command arguments:(NSArray *)arguments {
    if ((self = [super init])) {
        _command = [command copy];
        _arguments = [arguments copy];
        _line = [[NSMutableData alloc] init];
        _timerTarget = [[PortholeBadgeTimerTarget alloc] init];
        _timerTarget.owner = self;
    }
    return self;
}

- (void)publish:(NSNumber *)count {
    if (_hasCount && ((_lastCount == nil && count == nil) || (count && [_lastCount isEqualToNumber:count]))) return;
    [_lastCount release];
    _lastCount = [count retain];
    _hasCount = YES;
    [delegate badgeMonitor:self countChanged:count];
}

- (void)start {
    if (_running) return;
    _running = YES;
    [self publish:nil];
    [self launch];
}

- (void)cancelTimers {
    [_retryTimer invalidate]; [_retryTimer release]; _retryTimer = nil;
    [_drainTimer invalidate]; [_drainTimer release]; _drainTimer = nil;
}

- (void)closeSession {
    NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
    if (_output) [center removeObserver:self name:NSFileHandleReadCompletionNotification object:_output];
    if (_task) [center removeObserver:self name:NSTaskDidTerminateNotification object:_task];
    // The remote watcher observes this EOF even when the local helper outlives us.
    @try { [_input closeFile]; } @catch (NSException *unused) {}
    @try { [_output closeFile]; } @catch (NSException *unused) {}
    [_input release]; _input = nil;
    [_output release]; _output = nil;
    if (_task && [_task isRunning]) {
        PortholeBadgeTaskCleanup *cleanup = [[PortholeBadgeTaskCleanup alloc] initWithTask:_task];
        [cleanup release];
    }
    [_task release]; _task = nil;
    [_line setLength:0];
    _discarding = NO;
}

- (void)stop {
    _running = NO;
    [self cancelTimers];
    [self closeSession];
    [self publish:nil];
}

- (void)sessionEnded {
    if (!_task) return;
    [self cancelTimers];
    [self closeSession];
    [self publish:nil];
    if (_running) {
        _retryTimer = [[NSTimer scheduledTimerWithTimeInterval:1 target:_timerTarget
            selector:@selector(retry:) userInfo:nil repeats:NO] retain];
    }
}

- (void)taskExited:(NSNotification *)notification {
    if ([notification object] != _task || !_running) return;
    // Drain final stdout before clearing the badge. A descendant holding stdout
    // open cannot keep a dead command's state alive indefinitely.
    [_drainTimer invalidate]; [_drainTimer release];
    _drainTimer = [[NSTimer scheduledTimerWithTimeInterval:.25 target:_timerTarget
        selector:@selector(drainExpired:) userInfo:nil repeats:NO] retain];
}

- (void)launch {
    [_retryTimer invalidate]; [_retryTimer release]; _retryTimer = nil;
    if (!_running || _task) return;
    _task = [[NSTask alloc] init];
    NSPipe *input = [NSPipe pipe], *output = [NSPipe pipe];
    _input = [[input fileHandleForWriting] retain];
    _output = [[output fileHandleForReading] retain];
    NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
    [center addObserver:self selector:@selector(readCompleted:)
        name:NSFileHandleReadCompletionNotification object:_output];
    [center addObserver:self selector:@selector(taskExited:)
        name:NSTaskDidTerminateNotification object:_task];
    @try {
        [_task setLaunchPath:_command];
        [_task setArguments:_arguments ?: @[]];
        [_task setStandardInput:input];
        [_task setStandardOutput:output];
        [_task setStandardError:[NSFileHandle fileHandleWithNullDevice]];
        [_task launch];
        [_output readInBackgroundAndNotify];
    } @catch (NSException *error) {
        [self sessionEnded];
    }
}

static BOOL BadgeBoolean(id value) {
    return [value isKindOfClass:[NSNumber class]] && CFGetTypeID((CFTypeRef)value) == CFBooleanGetTypeID();
}

static NSNumber *BadgeCount(id value) {
    if (![value isKindOfClass:[NSNumber class]] || BadgeBoolean(value)) return nil;
    const char *type = [value objCType];
    // Mavericks parses large JSON integers as NSDecimalNumber ('d'), whose
    // doubleValue/longLongValue round INT64_MAX out of range. Parse its exact
    // decimal representation through the integer path below.
    if (![value isKindOfClass:[NSDecimalNumber class]] && (type[0] == 'f' || type[0] == 'd')) {
        double number = [value doubleValue];
        if (!isfinite(number) || number < 0 || floor(number) != number || number >= 9223372036854775808.0) return nil;
        return [NSNumber numberWithLongLong:(long long)number];
    }
    // stringValue avoids signed overflow for JSON unsigned integers above INT64_MAX.
    const char *text = [[value stringValue] UTF8String];
    if (!text || text[0] < '0' || text[0] > '9') return nil;
    char *end = NULL;
    errno = 0;
    unsigned long long number = strtoull(text, &end, 10);
    if (errno || *end || number > LLONG_MAX) return nil;
    return [NSNumber numberWithLongLong:(long long)number];
}

- (void)consumeLine {
    id value = [NSJSONSerialization JSONObjectWithData:_line options:0 error:NULL];
    if (![value isKindOfClass:[NSDictionary class]]) return;
    id known = [value objectForKey:@"known"], visible = [value objectForKey:@"visible"];
    NSNumber *count = BadgeCount([value objectForKey:@"count"]);
    if (!BadgeBoolean(known) || !BadgeBoolean(visible) || !count) return;
    [self publish:![known boolValue] ? nil : (![visible boolValue] ? @0 : count)];
}

- (void)readCompleted:(NSNotification *)notification {
    if ([notification object] != _output || !_running) return;
    NSData *data = [[notification userInfo] objectForKey:NSFileHandleNotificationDataItem];
    if (!data.length) { [self sessionEnded]; return; }
    const unsigned char *bytes = [data bytes];
    for (NSUInteger i = 0; i < data.length && _running; i++) {
        if (bytes[i] == '\n') {
            if (!_discarding && _line.length) [self consumeLine];
            [_line setLength:0];
            _discarding = NO;
        } else if (!_discarding) {
            if (_line.length >= 8192) { [_line setLength:0]; _discarding = YES; }
            else [_line appendBytes:bytes + i length:1];
        }
    }
    if (_running && _output) {
        @try { [_output readInBackgroundAndNotify]; }
        @catch (NSException *error) { [self sessionEnded]; }
    }
}

- (void)dealloc {
    _running = NO;
    _timerTarget.owner = nil;
    [self cancelTimers];
    [self closeSession];
    [_timerTarget release];
    [_command release]; [_arguments release]; [_line release]; [_lastCount release];
    [super dealloc];
}
@end
