#import "PortholeHostScreenState.h"

@implementation PortholeScreenSleepGate {
    PortholeScreenStateDelivery *_delivery;
    void (^_acknowledge)(long);
    NSMutableArray *_tokens;
    NSTimer *_timer;
    NSTimeInterval _limit, _deadline;
    BOOL _stopped;
}
- (instancetype)initWithDelivery:(PortholeScreenStateDelivery *)delivery
                        deadline:(NSTimeInterval)deadline acknowledge:(void (^)(long))acknowledge {
    if ((self = [super init])) {
        _delivery = [delivery retain]; _acknowledge = [acknowledge copy];
        _limit = deadline; _tokens = [[NSMutableArray alloc] init];
    }
    return self;
}
- (void)acknowledgePending {
    [_timer invalidate]; [_timer release]; _timer = nil;
    NSArray *tokens = [[_tokens copy] autorelease]; [_tokens removeAllObjects];
    for (NSNumber *token in tokens) _acknowledge([token longValue]);
}
- (void)willSleep:(long)token {
    if (_stopped) { _acknowledge(token); return; }
    [_tokens addObject:@(token)];
    [_delivery setReason:PortholeScreenSleeping active:YES];
    if (!_timer) {
        _deadline = [NSProcessInfo processInfo].systemUptime + _limit;
        _timer = [[NSTimer timerWithTimeInterval:0.02 target:self selector:@selector(check:)
                                      userInfo:nil repeats:YES] retain];
        [[NSRunLoop mainRunLoop] addTimer:_timer forMode:NSRunLoopCommonModes];
    }
}
- (void)check:(NSTimer *)timer {
    (void)timer;
    BOOL expired = [NSProcessInfo processInfo].systemUptime >= _deadline;
    if (![_delivery activationPending] || expired) {
        if (expired && [_delivery activationPending])
            NSLog(@"Porthole screen state: sleep deadline reached; activation remains pending");
        [self acknowledgePending];
    }
}
- (void)didWake {
    [self acknowledgePending];
    [_delivery setReason:PortholeScreenSleeping active:NO];
    [_delivery retryPending];
}
- (void)stop { _stopped = YES; [self acknowledgePending]; }
- (void)dealloc {
    [self stop]; [_delivery release]; [_tokens release]; [_acknowledge release]; [super dealloc];
}
@end
