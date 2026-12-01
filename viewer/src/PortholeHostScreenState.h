#import <Foundation/Foundation.h>

typedef NS_OPTIONS(NSUInteger, PortholeScreenReason) {
    PortholeScreenLocked = 1,
    PortholeScreenSaver = 2,
    PortholeScreenSleeping = 4,
};

// Main-runloop coordinator. Reasons feed ordered, bounded subprocess delivery.
@interface PortholeScreenStateDelivery : NSObject
- (instancetype)initWithCommand:(NSString *)command arguments:(NSArray *)arguments
                        timeout:(NSTimeInterval)timeout retryDelay:(NSTimeInterval)retryDelay;
- (void)seedLocked:(NSNumber *)locked screensaver:(BOOL)screensaver;
- (void)setReason:(PortholeScreenReason)reason active:(BOOL)active;
- (void)sessionReady;
- (void)retryPending;
- (void)stop;
- (BOOL)activationPending;
@end

// Power callback gate: completion or deadline acknowledges each sleep token once.
@interface PortholeScreenSleepGate : NSObject
- (instancetype)initWithDelivery:(PortholeScreenStateDelivery *)delivery
                        deadline:(NSTimeInterval)deadline acknowledge:(void (^)(long))acknowledge;
- (void)willSleep:(long)token;
- (void)didWake;
- (void)stop;
@end

// Owns distributed notifications and IOKit sleep acknowledgement, even tray-only.
@interface PortholeHostScreenState : NSObject
- (instancetype)initWithCommand:(NSString *)command slug:(NSString *)slug;
- (void)start;
- (void)sessionReady;
- (void)stop;
@end
