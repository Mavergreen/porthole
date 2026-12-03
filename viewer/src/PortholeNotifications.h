#import <Cocoa/Cocoa.h>
#include <stdint.h>

#import "PortholeNotificationReply.h"
#import "PortholeNotificationNavigation.h"

@class PortholeNotifications;
@protocol PortholeNotificationsDelegate <NSObject>
- (void)notifications:(PortholeNotifications *)notes activatedID:(uint32_t)nid hasDefaultAction:(BOOL)hasDefault;
@optional
- (void)notifications:(PortholeNotifications *)notes invokedID:(uint32_t)nid action:(NSString *)action;
- (void)notifications:(PortholeNotifications *)notes resumeTarget:(NSString *)target request:(NSString *)request;
- (void)notifications:(PortholeNotifications *)notes repliedID:(uint32_t)nid token:(NSString *)token text:(NSString *)text;
- (void)notifications:(PortholeNotifications *)notes recoverReplyText:(NSString *)text status:(NSString *)status;
- (void)notifications:(PortholeNotifications *)notes dismissedID:(uint32_t)nid;
@end

// Own only this remote session's notifications; never clear the app's other alerts.
@interface PortholeNotifications : NSObject <NSUserNotificationCenterDelegate>
@property(assign) id<PortholeNotificationsDelegate> delegate;
- (instancetype)initWithCenter:(NSUserNotificationCenter *)center;
- (void)showID:(uint32_t)nid replaces:(uint32_t)replaces summary:(NSString *)summary body:(NSString *)body defaultAction:(BOOL)hasDefault;
- (void)showID:(uint32_t)nid replaces:(uint32_t)replaces summary:(NSString *)summary body:(NSString *)body defaultAction:(BOOL)hasDefault replyToken:(NSString *)token;
- (void)showID:(uint32_t)nid replaces:(uint32_t)replaces summary:(NSString *)summary body:(NSString *)body defaultAction:(BOOL)hasDefault replyToken:(NSString *)token navigationTarget:(NSString *)target;
- (void)setActions:(NSArray *)actions imageData:(NSData *)image forID:(uint32_t)nid;
- (NSMenu *)actionsMenu;
- (void)invokeAction:(NSMenuItem *)item;
- (void)showID:(uint32_t)nid replaces:(uint32_t)replaces summary:(NSString *)summary body:(NSString *)body defaultAction:(BOOL)hasDefault replyToken:(NSString *)token navigationTarget:(NSString *)target actions:(NSArray *)actions imageData:(NSData *)image;
- (void)closeID:(uint32_t)nid;
- (void)handleLaunchNotification:(NSUserNotification *)note;
- (void)reconcileDeliveredNotifications;
- (void)replyResultID:(uint32_t)nid token:(NSString *)token status:(NSString *)status;
- (void)recoverPendingReplies;
- (void)stop;
@end
