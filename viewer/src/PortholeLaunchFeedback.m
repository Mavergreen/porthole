#import "PortholeLaunchFeedback.h"

const NSTimeInterval PortholeLaunchFallbackSeconds = 15;
static const NSTimeInterval kShowDelay = 0.5;

@implementation PortholeLaunchFeedback {
    id<PortholeLaunchFeedbackSink> _sink;
    BOOL _preparing;
    BOOL _showPending;    // ShowDelay scheduled
    BOOL _quiet;          // waiting on an install's build, whose own window shows it
    BOOL _ready;          // the launcher is done: nothing may put its window up any more
}

- (instancetype)initWithSink:(id<PortholeLaunchFeedbackSink>)sink preparing:(BOOL)preparing {
    if ((self = [super init])) { _sink = sink; _preparing = preparing; }
    return self;
}

- (void)show {
    _windowShowing = YES;
    [_sink feedbackShowWindow];
    [_sink feedbackCancel:PortholeFeedbackShowDelay];
    [_sink feedbackCancel:PortholeFeedbackFallback];
    _showPending = NO;
}

- (void)watch:(NSTimeInterval)after {   // a routine launch: the window only if it goes on too long
    if (after <= 0) [self show];
    else [_sink feedbackSchedule:PortholeFeedbackFallback after:after];
}

- (void)startAfterHold:(NSTimeInterval)held {
    if (_preparing) [self show];
    else [self watch:PortholeLaunchFallbackSeconds - held];
}

- (void)routineStep {
    if (!_quiet) return;
    _quiet = NO;
    [self watch:PortholeLaunchFallbackSeconds];
}

- (void)workStep {
    _quiet = NO;
    [_sink feedbackCancel:PortholeFeedbackFallback];
    if (_windowShowing || _showPending) return;
    _showPending = YES;
    [_sink feedbackSchedule:PortholeFeedbackShowDelay after:kShowDelay];
}

- (void)ask { [self show]; }
- (void)error { [self show]; }

- (void)hide {
    [_sink feedbackCancel:PortholeFeedbackShowDelay];
    [_sink feedbackCancel:PortholeFeedbackFallback];
    _showPending = NO;
    _windowShowing = NO;
    [_sink feedbackCloseWindow];
}

- (void)quiet {
    [self hide];
    _quiet = YES;
}

- (void)ready {
    _ready = YES;
    [self hide];
}

- (void)timerFired:(PortholeFeedbackTimer)timer {
    switch (timer) {
        case PortholeFeedbackShowDelay:
            _showPending = NO;
            if (!_windowShowing && !_ready) [self show];
            break;
        case PortholeFeedbackFallback:
            if (!_windowShowing && !_ready) [self show];
            break;
    }
}

@end
