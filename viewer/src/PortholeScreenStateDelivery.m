#import "PortholeHostScreenState.h"
#include <spawn.h>
#include <sys/wait.h>
#include <signal.h>
#include <fcntl.h>
#include <unistd.h>
#include <crt_externs.h>

@implementation PortholeScreenStateDelivery {
    NSString *_command;
    NSArray *_arguments;
    NSMutableArray *_pending;
    NSUInteger _reasons, _attempts;
    BOOL _ready, _stopped, _blocked, _timedOut, _lockKnown, _reconcileRequested;
    pid_t _pid;
    int _output;
    NSMutableData *_diagnostic;
    NSTimeInterval _timeout, _retryDelay, _deadline, _retryAt;
    NSTimer *_timer;
}
- (instancetype)initWithCommand:(NSString *)command arguments:(NSArray *)arguments
                        timeout:(NSTimeInterval)timeout retryDelay:(NSTimeInterval)retryDelay {
    if ((self = [super init])) {
        _command = [command copy]; _arguments = [arguments copy];
        _pending = [[NSMutableArray alloc] init];
        _timeout = timeout; _retryDelay = retryDelay; _output = -1;
    }
    return self;
}
- (void)seedLocked:(NSNumber *)locked screensaver:(BOOL)screensaver {
    if (_stopped) return;
    if (locked) _lockKnown = YES;
    if (screensaver) [self setReason:PortholeScreenSaver active:YES];
    if ([locked boolValue]) [self setReason:PortholeScreenLocked active:YES];
    else if (locked && !_reasons && !_pending.count) {
        [_pending addObject:@"inactive"]; [self pump];
    }
}
- (void)setReason:(PortholeScreenReason)reason active:(BOOL)active {
    if (_stopped) return;
    BOOL explicitUnlock = reason == PortholeScreenLocked && !active && !_lockKnown;
    if (reason == PortholeScreenLocked) _lockKnown = YES;
    NSUInteger old = _reasons;
    if (active) _reasons |= reason; else _reasons &= ~reason;
    if (!!old != !!_reasons || (explicitUnlock && !_reasons)) {
        [_pending addObject:_reasons ? @"active" : @"inactive"];
    }
    // Fresh activation is another opportunity to recover after Docker returns.
    if (active && old != _reasons) [self retryPending];
    else [self pump];
}
- (BOOL)activationPending { return [_pending containsObject:@"active"]; }
- (void)sessionReady {
    if (_stopped) return;
    _ready = YES;
    [self retryPending];
}
- (void)retryPending {
    if (_stopped) return;
    if (_blocked) {
        _blocked = NO; _attempts = 0; _retryAt = 0; _reconcileRequested = NO;
    } else if (_pid || _retryAt) _reconcileRequested = YES;
    [self pump];
}
- (void)ensureTimer {
    if (_timer) return;
    _timer = [[NSTimer timerWithTimeInterval:0.02 target:self selector:@selector(poll:)
                                  userInfo:nil repeats:YES] retain];
    [[NSRunLoop mainRunLoop] addTimer:_timer forMode:NSRunLoopCommonModes];
}
- (void)clearTimer { [_timer invalidate]; [_timer release]; _timer = nil; }
- (void)pump {
    if (_stopped || !_ready || _blocked || _pid || !_pending.count) return;
    if (_retryAt > [NSProcessInfo processInfo].systemUptime) { [self ensureTimer]; return; }
    _retryAt = 0; _attempts++;
    NSArray *args = [[@[_command] arrayByAddingObjectsFromArray:_arguments]
                     arrayByAddingObject:_pending[0]];
    char **argv = calloc(args.count + 1, sizeof(char *));
    for (NSUInteger i = 0; i < args.count; i++) argv[i] = strdup([args[i] UTF8String]);
    int fds[2]; int error = pipe(fds) == 0 ? 0 : errno;
    if (!error) {
        posix_spawnattr_t attr; posix_spawnattr_init(&attr);
        posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETPGROUP);
        posix_spawnattr_setpgroup(&attr, 0); // own group: timeout also kills Docker descendants
        posix_spawn_file_actions_t actions; posix_spawn_file_actions_init(&actions);
        posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0);
        posix_spawn_file_actions_adddup2(&actions, fds[1], STDOUT_FILENO);
        posix_spawn_file_actions_adddup2(&actions, fds[1], STDERR_FILENO);
        posix_spawn_file_actions_addclose(&actions, fds[0]);
        posix_spawn_file_actions_addclose(&actions, fds[1]);
        error = posix_spawn(&_pid, _command.fileSystemRepresentation, &actions, &attr, argv, *_NSGetEnviron());
        posix_spawn_file_actions_destroy(&actions); posix_spawnattr_destroy(&attr);
        close(fds[1]);
        if (!error) {
            _output = fds[0]; fcntl(_output, F_SETFL, O_NONBLOCK);
            fcntl(_output, F_SETFD, FD_CLOEXEC);
        } else close(fds[0]);
    }
    for (NSUInteger i = 0; i < args.count; i++) free(argv[i]);
    free(argv);
    if (error) {
        _pid = 0;
        NSLog(@"Porthole screen state: cannot launch %@: %s", _command, strerror(error));
        [self finished:NO]; return;
    }
    _timedOut = NO;
    _deadline = [NSProcessInfo processInfo].systemUptime + _timeout;
    [_diagnostic release]; _diagnostic = [[NSMutableData alloc] init];
    [self ensureTimer];
}
- (void)finished:(BOOL)success {
    if (success) { [_pending removeObjectAtIndex:0]; _attempts = 0; _reconcileRequested = NO; }
    else if (_attempts < 2) _retryAt = [NSProcessInfo processInfo].systemUptime + _retryDelay;
    else if (_reconcileRequested) {
        // A wake/readiness/activation during the failed attempt must not be lost.
        _reconcileRequested = NO; _attempts = 0; _retryAt = 0;
    }
    else {
        _blocked = YES;
        NSLog(@"Porthole screen state: delivery deferred until host activation, wake or session readiness");
    }
    if (_blocked || !_pending.count) [self clearTimer];
    else { [self ensureTimer]; [self pump]; }
}
- (void)poll:(NSTimer *)timer {
    (void)timer;
    if (!_pid) { [self pump]; return; }
    char buf[1024]; ssize_t n;
    // Bound work per tick even if a child keeps replenishing its output pipe.
    for (NSUInteger reads = 0; reads < 8 && (n = read(_output, buf, sizeof(buf))) > 0; reads++)
        if (_diagnostic.length < 4096) [_diagnostic appendBytes:buf length:MIN((NSUInteger)n, 4096 - _diagnostic.length)];
    int status = 0;
    pid_t result = waitpid(_pid, &status, WNOHANG);
    if (!result) {
        if (!_timedOut && [NSProcessInfo processInfo].systemUptime >= _deadline) {
            _timedOut = YES; kill(-_pid, SIGKILL);
            NSLog(@"Porthole screen state: command timed out after %.2f seconds", _timeout);
        }
        return;
    }
    _pid = 0; close(_output); _output = -1;
    BOOL success = result > 0 && !_timedOut && WIFEXITED(status) && WEXITSTATUS(status) == 0;
    if (!success) {
        NSString *detail = [[[NSString alloc] initWithData:_diagnostic encoding:NSUTF8StringEncoding] autorelease];
        NSLog(@"Porthole screen state: %@ failed: %@", _pending[0], detail ?: @"no diagnostic");
    }
    [self finished:success];
}
- (void)stop {
    if (_stopped) return;
    _stopped = YES; [self clearTimer];
    if (_pid) {
        pid_t pid = _pid; _pid = 0; kill(-pid, SIGKILL);
        // Reap away from the Cocoa thread; a killed process can still be exiting.
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
            int status; while (waitpid(pid, &status, 0) < 0 && errno == EINTR) {}
        });
    }
    if (_output >= 0) { close(_output); _output = -1; }
    [_pending removeAllObjects];
}
- (void)dealloc {
    [self stop]; [_command release]; [_arguments release]; [_pending release];
    [_diagnostic release]; [super dealloc];
}
@end
