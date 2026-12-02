#ifndef PORTHOLE_NOTIFICATION_NAVIGATION_H
#define PORTHOLE_NOTIFICATION_NAVIGATION_H
#import <Foundation/Foundation.h>
#import "PortholeNotificationReply.h"

static inline BOOL PortholeNavigationTargetValid(NSString *target) {
    if (![target isKindOfClass:[NSString class]]) return NO;
    NSData *bytes = [target dataUsingEncoding:NSUTF8StringEncoding allowLossyConversion:NO];
    return bytes.length > 0 && bytes.length <= 4096 &&
        [target rangeOfCharacterFromSet:[NSCharacterSet characterSetWithRange:NSMakeRange(0, 1)]].location == NSNotFound;
}
static inline BOOL PortholeNavigationStatusValid(NSString *status) {
    return [@[@"opened", @"not-found", @"profile-mismatch", @"unsupported", @"unavailable", @"unknown", @"canceled"] containsObject:status];
}

@class PortholeNotificationNavigation;
@protocol PortholeNotificationNavigationDelegate <NSObject>
- (void)notificationNavigation:(PortholeNotificationNavigation *)navigation sendRequest:(NSString *)request target:(NSString *)target;
- (void)notificationNavigationOpenApp:(PortholeNotificationNavigation *)navigation;
@optional
- (void)notificationNavigationDidOpen:(PortholeNotificationNavigation *)navigation;
@end

// Main-run-loop state: latest click wins, and only a matching result can fall back.
@interface PortholeNotificationNavigation : NSObject
@property(assign) id<PortholeNotificationNavigationDelegate> delegate;
@property(readonly, copy) NSString *request;
@property(readonly, copy) NSString *target;
- (void)resumeTarget:(NSString *)target request:(NSString *)request;
- (void)serverAvailable:(BOOL)available;
- (void)resultRequest:(NSString *)request status:(NSString *)status;
- (void)stop;
@end

#endif
