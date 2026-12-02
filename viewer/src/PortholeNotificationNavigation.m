#import "PortholeNotificationNavigation.h"

@implementation PortholeNotificationNavigation {
    NSMutableSet *_seen;
    NSString *_request;
    NSString *_target;
    NSTimer *_timer;
    BOOL _hello, _available, _sent, _stopped;
}
- (instancetype)init {
    if ((self = [super init])) _seen = [[NSMutableSet alloc] init];
    return self;
}
- (NSString *)request { return _request; }
- (NSString *)target { return _target; }
- (void)clearPending {
    [_timer invalidate]; [_timer release]; _timer = nil;
    [_request release]; _request = nil;
    [_target release]; _target = nil;
    _sent = NO;
}
- (void)expired:(NSTimer *)timer {
    (void)timer;
    [self resultRequest:_request status:@"unknown"];
}
- (void)flush {
    if (_stopped || !_request || !_hello || _sent) return;
    if (!_available) { [self resultRequest:_request status:@"unsupported"]; return; }
    _sent = YES;
    // The server's adapter-startup deadline is 30s. Recover if its final result
    // is lost, without retrying or leaving an intent pending indefinitely.
    _timer = [[NSTimer timerWithTimeInterval:35 target:self selector:@selector(expired:)
                                   userInfo:nil repeats:NO] retain];
    [[NSRunLoop mainRunLoop] addTimer:_timer forMode:NSRunLoopCommonModes];
    [_delegate notificationNavigation:self sendRequest:_request target:_target];
}
- (void)resumeTarget:(NSString *)target request:(NSString *)request {
    if (_stopped || !PortholeNavigationTargetValid(target) || !PortholeReplyTokenValid(request) ||
        [_seen containsObject:request]) return;
    [_seen addObject:request];
    [self clearPending];
    _request = [request copy]; _target = [target copy];
    [self flush];
}
- (void)serverAvailable:(BOOL)available {
    if (_stopped) return;
    _hello = YES; _available = available;
    [self flush];
}
- (void)resultRequest:(NSString *)request status:(NSString *)status {
    if (_stopped || ![_request isEqual:request] || !PortholeNavigationStatusValid(status)) return;
    [self clearPending];
    if ([status isEqual:@"opened"]) {
        if ([_delegate respondsToSelector:@selector(notificationNavigationDidOpen:)])
            [_delegate notificationNavigationDidOpen:self];
    } else if (![status isEqual:@"canceled"]) [_delegate notificationNavigationOpenApp:self];
}
- (void)stop { _stopped = YES; [self clearPending]; }
- (void)dealloc { [self stop]; [_seen release]; [super dealloc]; }
@end
