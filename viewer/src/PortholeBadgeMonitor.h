#import <Foundation/Foundation.h>
@class PortholeBadgeMonitor;

@protocol PortholeBadgeMonitorDelegate <NSObject>
// Main run loop only. nil is unknown/disconnected, zero clears the badge.
- (void)badgeMonitor:(PortholeBadgeMonitor *)monitor countChanged:(NSNumber *)count;
@end

// Labels cap only their presentation; the monitor retains the exact int64 count.
NSString *PortholeDockBadgeLabel(NSNumber *count);

// Use start/stop/delegate on the main run loop. Closing stdin tells the remote
// watcher to exit; helper failures reconnect with bounded frequency.
@interface PortholeBadgeMonitor : NSObject
@property(assign) id<PortholeBadgeMonitorDelegate> delegate;
- (instancetype)initWithCommand:(NSString *)command arguments:(NSArray *)arguments;
- (void)start;
- (void)stop;
@end
