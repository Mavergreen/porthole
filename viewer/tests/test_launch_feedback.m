#import <Foundation/Foundation.h>
#import "PortholeLaunchFeedback.h"
#include <assert.h>
#include <stdio.h>

// Records what the policy asks of the app: "show", "close", "sched:<timer>:<seconds>", "cancel:<timer>".
@interface Sink : NSObject <PortholeLaunchFeedbackSink>
@property(retain) NSMutableArray *log;
@end
@implementation Sink
- (id)init { if ((self = [super init])) _log = [[NSMutableArray alloc] init]; return self; }
- (void)dealloc { [_log release]; [super dealloc]; }
static NSString *timerName(PortholeFeedbackTimer t) {
    return t == PortholeFeedbackShowDelay ? @"ShowDelay" : @"Fallback";
}
- (void)feedbackShowWindow { [_log addObject:@"show"]; }
- (void)feedbackCloseWindow { [_log addObject:@"close"]; }
- (void)feedbackSchedule:(PortholeFeedbackTimer)t after:(NSTimeInterval)s {
    [_log addObject:[NSString stringWithFormat:@"sched:%@:%g", timerName(t), s]]; }
- (void)feedbackCancel:(PortholeFeedbackTimer)t { [_log addObject:[@"cancel:" stringByAppendingString:timerName(t)]]; }
- (BOOL)has:(NSString *)e { return [_log containsObject:e]; }
- (BOOL)hasPrefix:(NSString *)p { for (NSString *x in _log) if ([x hasPrefix:p]) return YES; return NO; }
@end

static Sink *sink;
static PortholeLaunchFeedback *fresh(BOOL preparing) {
    sink = [[[Sink alloc] init] autorelease];
    return [[[PortholeLaunchFeedback alloc] initWithSink:sink preparing:preparing] autorelease];
}

static void routine_open_shows_nothing(void) {
    PortholeLaunchFeedback *f = fresh(NO);
    [f startAfterHold:0]; [f routineStep]; [f routineStep]; [f ready];
    assert(![sink has:@"show"]);
    assert([sink has:@"sched:Fallback:15"]);
}

static void fallback_gets_what_the_hold_left(void) {
    PortholeLaunchFeedback *f = fresh(NO);
    [f startAfterHold:4];
    assert([sink has:@"sched:Fallback:11"] && ![sink has:@"show"]);
}

static void hold_to_the_limit_shows_at_once(void) {
    PortholeLaunchFeedback *f = fresh(NO);
    [f startAfterHold:PortholeLaunchFallbackSeconds];
    assert([sink has:@"show"] && f.windowShowing && ![sink hasPrefix:@"sched:Fallback"]);
}

static void work_step_shows_after_delay(void) {
    PortholeLaunchFeedback *f = fresh(NO);
    [f startAfterHold:0]; [f routineStep]; [f workStep];
    assert([sink has:@"sched:ShowDelay:0.5"] && [sink has:@"cancel:Fallback"]);
    assert(![sink has:@"show"] && !f.windowShowing);
    [f timerFired:PortholeFeedbackShowDelay];
    assert([sink has:@"show"] && f.windowShowing);
}

static void routine_after_work_keeps_window(void) {
    PortholeLaunchFeedback *f = fresh(NO);
    [f startAfterHold:0]; [f routineStep]; [f workStep]; [f timerFired:PortholeFeedbackShowDelay]; [f routineStep];
    assert(![sink has:@"close"] && f.windowShowing);
}

static void ask_and_error_show_at_once(void) {
    PortholeLaunchFeedback *f = fresh(NO);
    [f startAfterHold:0]; [f ask];
    assert([sink has:@"show"] && f.windowShowing);
    f = fresh(NO);
    [f startAfterHold:0]; [f error];
    assert([sink has:@"show"] && f.windowShowing);
}

static void fallback_shows_stuck_launch(void) {
    PortholeLaunchFeedback *f = fresh(NO);
    [f startAfterHold:0]; [f routineStep]; [f timerFired:PortholeFeedbackFallback];
    assert([sink has:@"show"]);
}

static void quiet_cancels_and_rearms(void) {
    PortholeLaunchFeedback *f = fresh(NO);
    [f startAfterHold:2]; [f quiet];
    assert([sink has:@"cancel:ShowDelay"] && [sink has:@"cancel:Fallback"]);
    assert([sink has:@"close"] && !f.windowShowing);
    [sink.log removeAllObjects];
    [f routineStep];
    assert([sink has:@"sched:Fallback:15"]);
}

// A late timer can't put the launch window over an app that's already up.
static void ready_ends_the_launch(void) {
    PortholeLaunchFeedback *f = fresh(NO);
    [f startAfterHold:0]; [f routineStep]; [f workStep]; [f ready];
    [f timerFired:PortholeFeedbackFallback];
    [f timerFired:PortholeFeedbackShowDelay];
    assert(![sink has:@"show"] && !f.windowShowing);
}

static void preparing_shows_at_once(void) {
    PortholeLaunchFeedback *f = fresh(YES);
    [f startAfterHold:0];
    assert([sink.log[0] isEqualToString:@"show"]);
}

int main(void) {
    @autoreleasepool {
        routine_open_shows_nothing();
        fallback_gets_what_the_hold_left();
        hold_to_the_limit_shows_at_once();
        work_step_shows_after_delay();
        routine_after_work_keeps_window();
        ask_and_error_show_at_once();
        fallback_shows_stuck_launch();
        quiet_cancels_and_rearms();
        ready_ends_the_launch();
        preparing_shows_at_once();
        printf("test_launch_feedback: OK\n");
    }
    return 0;
}
