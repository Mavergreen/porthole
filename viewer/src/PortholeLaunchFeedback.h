// PortholeLaunchFeedback -- decides what a launch shows while its launcher works: nothing for the
// steps every launch takes (the Dock bounces while main() holds the launch), the launch window for real
// work (after a moment), a question or an error (at once), or a launch that is taking too long. The app
// does the showing.
#import <Foundation/Foundation.h>

// How long a launch may go unseen (bouncing, then nothing) before its window shows where it's got to.
extern const NSTimeInterval PortholeLaunchFallbackSeconds;

typedef NS_ENUM(NSInteger, PortholeFeedbackTimer) {
    PortholeFeedbackShowDelay,    // a work step's window, if the work takes a moment
    PortholeFeedbackFallback,     // a launch that hasn't finished: show where it's got to
};

@protocol PortholeLaunchFeedbackSink <NSObject>
- (void)feedbackShowWindow;
- (void)feedbackCloseWindow;
- (void)feedbackSchedule:(PortholeFeedbackTimer)timer after:(NSTimeInterval)seconds;
- (void)feedbackCancel:(PortholeFeedbackTimer)timer;
@end

@interface PortholeLaunchFeedback : NSObject
- (instancetype)initWithSink:(id<PortholeLaunchFeedbackSink>)sink preparing:(BOOL)preparing;  // sink not retained
- (void)startAfterHold:(NSTimeInterval)held;   // held: how long main() already held the launch
- (void)routineStep;
- (void)workStep;
- (void)ask;
- (void)error;
- (void)quiet;          // an install's window is showing this app's build
- (void)ready;
- (void)timerFired:(PortholeFeedbackTimer)timer;
@property(readonly, nonatomic) BOOL windowShowing;
@end
