#import "PortholeHostScreenState.h"
#import <Cocoa/Cocoa.h>
#import <ApplicationServices/ApplicationServices.h>
#import <IOKit/pwr_mgt/IOPMLib.h>
#import <IOKit/IOMessage.h>

@interface PortholeHostScreenState ()
- (void)powerMessage:(natural_t)message argument:(void *)argument;
@end

static void powerChanged(void *context, io_service_t service, natural_t message, void *argument) {
    (void)service;
    [(PortholeHostScreenState *)context powerMessage:message argument:argument];
}

@implementation PortholeHostScreenState {
    PortholeScreenStateDelivery *_delivery;
    PortholeScreenSleepGate *_sleep;
    IONotificationPortRef _notifications;
    io_connect_t _power;
    io_object_t _notifier;
    BOOL _started, _stopped;
}
- (instancetype)initWithCommand:(NSString *)command slug:(NSString *)slug {
    if ((self = [super init]))
        _delivery = [[PortholeScreenStateDelivery alloc] initWithCommand:command arguments:@[slug]
            timeout:3.0 retryDelay:1.0];
    return self;
}
- (void)start {
    if (_started || _stopped) return;
    _started = YES;
    NSDistributedNotificationCenter *center = [NSDistributedNotificationCenter defaultCenter];
    for (NSString *name in @[@"com.apple.screenIsLocked", @"com.apple.screenIsUnlocked",
                            @"com.apple.screensaver.didstart", @"com.apple.screensaver.didstop"])
        [center addObserver:self selector:@selector(screenChanged:) name:name object:nil
            suspensionBehavior:NSNotificationSuspensionBehaviorDeliverImmediately];

    // CGSSessionScreenIsLocked is optional session metadata on 10.9. Missing is
    // unknown, never proof that a session is unlocked.
    NSDictionary *session = (NSDictionary *)CGSessionCopyCurrentDictionary();
    id locked = session[@"CGSSessionScreenIsLocked"];
    if (![locked isKindOfClass:[NSNumber class]]) locked = nil;
    BOOL saver = NO;
    for (NSRunningApplication *app in [[NSWorkspace sharedWorkspace] runningApplications])
        if ([app.bundleIdentifier isEqualToString:@"com.apple.ScreenSaver.Engine"]) saver = YES;
    [_delivery seedLocked:locked screensaver:saver];
    [session release];

    _power = IORegisterForSystemPower(self, &_notifications, powerChanged, &_notifier);
    if (_power) {
        io_connect_t port = _power; // capture the port, not self (no retain cycle)
        _sleep = [[PortholeScreenSleepGate alloc] initWithDelivery:_delivery deadline:4.0
            acknowledge:^(long token) { IOAllowPowerChange(port, token); }];
        CFRunLoopAddSource(CFRunLoopGetMain(), IONotificationPortGetRunLoopSource(_notifications), kCFRunLoopCommonModes);
    } else NSLog(@"Porthole screen state: cannot observe system sleep");
}
- (void)screenChanged:(NSNotification *)notification {
    if (!_started || _stopped) return;
    NSString *name = notification.name;
    if ([name isEqualToString:@"com.apple.screenIsLocked"])
        [_delivery setReason:PortholeScreenLocked active:YES];
    else if ([name isEqualToString:@"com.apple.screenIsUnlocked"])
        [_delivery setReason:PortholeScreenLocked active:NO];
    else if ([name isEqualToString:@"com.apple.screensaver.didstart"])
        [_delivery setReason:PortholeScreenSaver active:YES];
    else if ([name isEqualToString:@"com.apple.screensaver.didstop"])
        [_delivery setReason:PortholeScreenSaver active:NO];
}
- (void)powerMessage:(natural_t)message argument:(void *)argument {
    if (message == kIOMessageCanSystemSleep) IOAllowPowerChange(_power, (long)argument);
    else if (message == kIOMessageSystemWillSleep) [_sleep willSleep:(long)argument];
    else if (message == kIOMessageSystemHasPoweredOn) [_sleep didWake];
}
- (void)sessionReady { if (!_stopped) [_delivery sessionReady]; }
- (void)stop {
    if (_stopped) return;
    _stopped = YES;
    [[NSDistributedNotificationCenter defaultCenter] removeObserver:self];
    [_sleep stop]; // acknowledge before closing the power connection
    [_delivery stop];
    if (_notifications) {
        CFRunLoopRemoveSource(CFRunLoopGetMain(), IONotificationPortGetRunLoopSource(_notifications), kCFRunLoopCommonModes);
        if (_notifier) IODeregisterForSystemPower(&_notifier);
        if (_power) IOServiceClose(_power);
        IONotificationPortDestroy(_notifications);
        _notifications = NULL; _power = 0; _notifier = 0;
    }
}
- (void)dealloc { [self stop]; [_sleep release]; [_delivery release]; [super dealloc]; }
@end
