// Exercise real Xpra packet decoding, shell callbacks, and native notification lifecycle.
#define PortholeRunDetached PortholeTestRunDetached
#define main PortholeViewerEntryPoint
#include "../src/main.m"
#undef main
#undef PortholeRunDetached
static NSArray *recordedDetached;
static NSUInteger detachedCount;
void PortholeTestRunDetached(NSArray *command) {
    [recordedDetached release]; recordedDetached = [command copy]; detachedCount++;
}
#import "PortholeClient.h"
#import "PortholeProtocol.h"
#import "PortholeNotifications.h"
#include <assert.h>
#include <unistd.h>
#include <stdio.h>
#include <string.h>

// Notification Center is an external process. Keep its copy-on-delivery behavior,
// while observing delivery/removal without posting banners from a unit test.
@interface NotificationCenter : NSObject
@property(retain) NSMutableArray *delivered;
@property(retain) NSMutableArray *pending;
@property BOOL delayDelivery;
@property(assign) id<NSUserNotificationCenterDelegate> delegate;
@end
@implementation NotificationCenter
- (instancetype)init { if ((self = [super init])) { _delivered = [[NSMutableArray alloc] init]; _pending = [[NSMutableArray alloc] init]; } return self; }
- (NSArray *)deliveredNotifications { return [[_delivered copy] autorelease]; }
- (void)deliverNotification:(NSUserNotification *)note {
    NSUserNotification *copy = [[note copy] autorelease];
    if (_delayDelivery) { [_pending addObject:copy]; return; }
    [_delivered addObject:copy];
    if ([_delegate respondsToSelector:@selector(userNotificationCenter:didDeliverNotification:)])
        [_delegate userNotificationCenter:(id)self didDeliverNotification:copy];
}
- (void)removeDeliveredNotification:(NSUserNotification *)note {
    for (NSUserNotification *delivered in [[_delivered copy] autorelease])
        if ([delivered.identifier isEqual:note.identifier]) [_delivered removeObjectIdenticalTo:delivered];
}
- (void)dealloc { [_delivered release]; [_pending release]; [super dealloc]; }
@end

@interface ActivationRecord : NSObject <PortholeNotificationsDelegate>
@property uint32_t lastID;
@property BOOL lastDefault;
@property NSUInteger count;
@property NSUInteger dismissCount;
@property uint32_t lastDismissedID;
@property NSUInteger navigationCount;
@property(copy) NSString *navigationTarget;
@property(copy) NSString *navigationRequest;
@property NSUInteger replyCount;
@property NSUInteger customCount;
@property(copy) NSString *customAction;
@property NSUInteger recoveryCount;
@property(copy) NSString *lastToken;
@property(copy) NSString *lastText;
@property(copy) NSString *lastStatus;
@end
@implementation ActivationRecord
- (void)notifications:(PortholeNotifications *)notes invokedID:(uint32_t)nid action:(NSString *)action { self.customCount++; self.lastID=nid; self.customAction=action; }
- (void)notifications:(PortholeNotifications *)notes resumeTarget:(NSString *)target request:(NSString *)request {
    self.navigationCount++; self.navigationTarget = target; self.navigationRequest = request;
}
- (void)notifications:(PortholeNotifications *)notes repliedID:(uint32_t)nid token:(NSString *)token text:(NSString *)text {
    self.replyCount++; self.lastID = nid; self.lastToken = token; self.lastText = text;
}
- (void)notifications:(PortholeNotifications *)notes recoverReplyText:(NSString *)text status:(NSString *)status {
    self.recoveryCount++; self.lastText = text; self.lastStatus = status;
}
- (void)dealloc { [_navigationTarget release]; [_navigationRequest release]; [_lastToken release]; [_lastText release]; [_lastStatus release]; [super dealloc]; }
- (void)notifications:(PortholeNotifications *)notes dismissedID:(uint32_t)nid {
    (void)notes; self.dismissCount++; self.lastDismissedID = nid;
}
- (void)notifications:(PortholeNotifications *)notes activatedID:(uint32_t)nid hasDefaultAction:(BOOL)hasDefault {
    (void)notes; self.lastID = nid; self.lastDefault = hasDefault; self.count++;
}
@end
@interface ClickedNotification : NSObject
@property(copy) NSString *identifier;
@property NSUserNotificationActivationType simulatedActivation;
@property(retain) NSDictionary *userInfo;
@property(retain) NSAttributedString *response;
@end
@implementation ClickedNotification
- (NSUserNotificationActivationType)activationType { return _simulatedActivation; }
- (void)dealloc { [_identifier release]; [_userInfo release]; [_response release]; [super dealloc]; }
@end
@interface ActionClient : PortholeClient
@property(retain) NSMutableArray *packets;
@end
@implementation ActionClient
- (void)sendPacket:(NSArray *)value { [self.packets addObject:value]; }
- (void)dealloc { [_packets release]; [super dealloc]; }
@end
// The window boundary is replaced only for headless lifecycle checks. The
// actual app delegate's Quit/disconnect/last-recovery behavior remains real.
@interface RecoveryMarker : NSObject
@property(assign) id delegate;
@end
@implementation RecoveryMarker
@end
@interface RecoveryLifecycleDelegate : PortholeAppDelegate
@property NSUInteger replies;
@property NSUInteger recoveries;
@property(copy) NSString *recoveredText;
@end
@implementation RecoveryLifecycleDelegate
- (void)notifications:(PortholeNotifications *)notes repliedID:(uint32_t)nid token:(NSString *)token text:(NSString *)text {
    self.replies++;
}
- (void)notifications:(PortholeNotifications *)notes recoverReplyText:(NSString *)text status:(NSString *)status {
    self.recoveries++; self.recoveredText = text;
    RecoveryMarker *marker = [[[RecoveryMarker alloc] init] autorelease];
    marker.delegate = self;
    [self setValue:[NSMutableSet setWithObject:marker] forKey:@"replyRecoveryWindows"];
}
- (void)dealloc { [_recoveredText release]; [super dealloc]; }
@end
@interface NavigationWindow : NSObject
@property NSUInteger frontCount;
@end
@implementation NavigationWindow
- (void)showFront { self.frontCount++; }
@end
@interface NavigationAppDelegate : PortholeAppDelegate
@property(retain) NSMutableArray *navigationSent;
@property NSUInteger fallbackOpened;
@end
@implementation NavigationAppDelegate
- (instancetype)initWithHeldLaunch:(PortholeLaunchSession *)launch held:(NSTimeInterval)held hostScreenState:(PortholeHostScreenState *)state {
    if ((self = [super initWithHeldLaunch:launch held:held hostScreenState:state]))
        _navigationSent = [[NSMutableArray alloc] init];
    return self;
}
- (void)notificationNavigation:(PortholeNotificationNavigation *)navigation sendRequest:(NSString *)request target:(NSString *)target {
    [self.navigationSent addObject:@[request, target]];
}
- (void)notifications:(PortholeNotifications *)notes activatedID:(uint32_t)nid hasDefaultAction:(BOOL)hasDefault {
    assert(nid == 0 && !hasDefault); self.fallbackOpened++;
}
- (void)dealloc { [_navigationSent release]; [super dealloc]; }
@end
static ClickedNotification *click(NSUserNotification *note) {
    ClickedNotification *clicked = [[[ClickedNotification alloc] init] autorelease];
    clicked.identifier = note.identifier;
    clicked.userInfo = note.userInfo;
    clicked.simulatedActivation = NSUserNotificationActivationTypeContentsClicked;
    return clicked;
}
static void packet(PortholeClient *client, NSArray *value) {
    [client transport:nil didReceivePayload:[PortholeProtocol encodeValue:value] rawChunks:@{}];
}
static void navigationAvailable(void *ctx, int available) {
    NSMutableDictionary *record = (NSMutableDictionary *)ctx;
    record[@"available"] = @(available);
    record[@"hellos"] = @([record[@"hellos"] unsignedIntegerValue] + 1);
}
static void navigationResult(void *ctx, const char *request, const char *status) {
    [(NSMutableArray *)((NSMutableDictionary *)ctx)[@"results"] addObject:
        @[[NSString stringWithUTF8String:request], [NSString stringWithUTF8String:status]]];
}
static void replyResult(void *ctx, uint32_t nid, const char *token, const char *status) {
    [(PortholeNotifications *)ctx replyResultID:nid token:[NSString stringWithUTF8String:token]
                                       status:[NSString stringWithUTF8String:status]];
}
static ClickedNotification *reply(NSUserNotification *note, NSString *text) {
    ClickedNotification *value = click(note);
    value.simulatedActivation = NSUserNotificationActivationTypeReplied;
    value.response = [[[NSAttributedString alloc] initWithString:text] autorelease];
    return value;
}
static NSArray *show(NSString *type, NSNumber *nid, NSNumber *replaces, NSString *body) {
    return @[type, @"", nid, @"Signal", replaces, @"", @"Test message", body, @5000];
}
int main(void) {
    @autoreleasepool {
        // Signal wraps names in first-strong isolates, which Mavericks draws as boxes.
        assert([PortholeLegacyBidi(@"\u2068Rachel\u2069 in \u2068Group\u2069")
                isEqual:@"\u202ARachel\u202C in \u202AGroup\u202C"]);
        assert([PortholeLegacyBidi(@"\u2068 \u05E9\u05DC\u05D5\u05DD\u2069") isEqual:@"\u202B \u05E9\u05DC\u05D5\u05DD\u202C"]);
        assert([PortholeLegacyBidi(@"\u2066a\u2069\u2067b\u2069") isEqual:@"\u202Aa\u202C\u202Bb\u202C"]);
        assert([PortholeLegacyBidi(@"plain") isEqual:@"plain"] && PortholeLegacyBidi(nil) == nil);
        NotificationCenter *center = [[[NotificationCenter alloc] init] autorelease];
        NSUserNotification *unrelated = [[[NSUserNotification alloc] init] autorelease];
        unrelated.identifier = @"unrelated"; [center deliverNotification:unrelated];
        PortholeNotifications *notifications = [[[PortholeNotifications alloc]
            initWithCenter:(NSUserNotificationCenter *)center] autorelease];
        assert(center.delegate == (id)notifications);
        PortholeAppDelegate *delegate = [[PortholeAppDelegate alloc] initWithHeldLaunch:nil held:0 hostScreenState:nil];
        [delegate setValue:notifications forKey:@"notifications"];
        rds_callbacks cb = {0}; cb.ctx = delegate; cb.notify = cb_notify; cb.notify_close = cb_notify_close;
        PortholeClient *client = [[[PortholeClient alloc] initWithSocketPath:@"/unused" callbacks:&cb] autorelease];

        packet(client, show(@"notify_show", @42, @0, @"First message"));
        packet(client, show(@"notification-show", @77, @0, @"Another conversation"));
        assert(center.delivered.count == 3);
        assert([[(NSUserNotification *)center.delivered[1] informativeText] isEqual:@"First message"]);
        packet(client, @[@"notification-close", @42]);
        assert(center.delivered.count == 2);
        assert([[(NSUserNotification *)center.delivered[1] informativeText] isEqual:@"Another conversation"]);
        packet(client, @[@"notify_close", @42]); // duplicates and unknown IDs are harmless
        packet(client, @[@"notify_close", @999]);
        assert(center.delivered.count == 2);

        packet(client, show(@"notify_show", @77, @0, @"Updated conversation"));
        assert(center.delivered.count == 2);
        packet(client, show(@"notify_show", @88, @77, @"Replacement ID"));
        assert(center.delivered.count == 2);
        assert([[(NSUserNotification *)center.delivered[1] informativeText] isEqual:@"Replacement ID"]);
        packet(client, @[@"notify_close", @77]);
        assert(center.delivered.count == 2);
        packet(client, @[@"notify_close", @88]);
        assert(center.delivered.count == 1);
        assert([[(NSUserNotification *)center.delivered[0] identifier] isEqual:@"unrelated"]);

        // Truncated packets, nonnumeric IDs, and out-of-range IDs cannot remove anything.
        for (NSArray *bad in @[@[@"notify_close"], @[@"notify_close", @{}],
             @[@"notify_close", @(-1)], @[@"notify_close", @4294967296ULL],
             @[@"notify_show"], show(@"notify_show", @0, @0, @"invalid")]) packet(client, bad);
        assert(center.delivered.count == 1);
        packet(client, show(@"notify_show", @4294967295ULL, @0, @"Largest D-Bus ID"));
        assert(center.delivered.count == 2);
        packet(client, @[@"notify_close", @4294967295ULL]);
        assert(center.delivered.count == 1);
        ActivationRecord *activation = [[[ActivationRecord alloc] init] autorelease];
        notifications.delegate = activation;
        NSArray *defaultActions = @[@"other", @"Other", @"default", @"Open conversation"];
        packet(client, [show(@"notify_show", @91, @0, @"Click me") arrayByAddingObjectsFromArray:@[@"", defaultActions]]);
        ClickedNotification *clicked = click(center.delivered.lastObject);
        [notifications userNotificationCenter:(id)center didActivateNotification:(id)clicked];
        assert(activation.count == 1 && activation.lastID == 91 && activation.lastDefault);
        assert(center.delivered.count == 1);
        [notifications userNotificationCenter:(id)center didActivateNotification:(id)clicked];
        assert(activation.count == 1); // a duplicate click cannot run the action twice

        packet(client, [show(@"notification-show", @92, @0, @"No default") arrayByAddingObjectsFromArray:@[@"", @[@"dismiss", @"Dismiss"]]]);
        [notifications userNotificationCenter:(id)center didActivateNotification:(id)click(center.delivered.lastObject)];
        assert(activation.count == 2 && activation.lastID == 92 && !activation.lastDefault);
        packet(client, [show(@"notify_show", @93, @0, @"Malformed actions") arrayByAddingObjectsFromArray:@[@"", @[@"default"]]]);
        [notifications userNotificationCenter:(id)center didActivateNotification:(id)click(center.delivered.lastObject)];
        assert(activation.count == 3 && !activation.lastDefault);

        packet(client, [show(@"notify_show", @94, @0, @"Already read") arrayByAddingObjectsFromArray:@[@"", defaultActions]]);
        clicked = click(center.delivered.lastObject);
        packet(client, @[@"notify_close", @94]);
        [notifications userNotificationCenter:(id)center didActivateNotification:(id)clicked];
        assert(activation.count == 3);
        packet(client, [show(@"notify_show", @95, @0, @"Old conversation") arrayByAddingObjectsFromArray:@[@"", defaultActions]]);
        clicked = click(center.delivered.lastObject);
        packet(client, [show(@"notify_show", @96, @95, @"New conversation") arrayByAddingObjectsFromArray:@[@"", defaultActions]]);
        [notifications userNotificationCenter:(id)center didActivateNotification:(id)clicked];
        assert(activation.count == 3);
        ClickedNotification *current = click(center.delivered.lastObject);
        current.simulatedActivation = NSUserNotificationActivationTypeNone;
        [notifications userNotificationCenter:(id)center didActivateNotification:(id)current];
        assert(activation.count == 3);
        current.simulatedActivation = NSUserNotificationActivationTypeActionButtonClicked;
        [notifications userNotificationCenter:(id)center didActivateNotification:(id)current];
        assert(activation.count == 4 && activation.lastID == 96 && activation.lastDefault);
        assert(center.delivered.count == 1);

        // Signal normally replaces using the same Linux ID. A queued old click
        // must never activate the newer conversation now represented by that ID.
        packet(client, [show(@"notify_show", @97, @0, @"Old same-ID conversation") arrayByAddingObjectsFromArray:@[@"", defaultActions]]);
        clicked = click(center.delivered.lastObject);
        packet(client, [show(@"notify_show", @97, @97, @"New same-ID conversation") arrayByAddingObjectsFromArray:@[@"", defaultActions]]);
        [notifications userNotificationCenter:(id)center didActivateNotification:(id)clicked];
        assert(activation.count == 4);
        [notifications userNotificationCenter:(id)center didActivateNotification:(id)click(center.delivered.lastObject)];
        assert(activation.count == 5 && activation.lastID == 97 && activation.lastDefault);
        assert(center.delivered.count == 1);

        // A prior process's notification cannot reuse an ID against this session.
        // It should still open the app, without claiming to know a conversation.
        NSUserNotification *older = [[[NSUserNotification alloc] init] autorelease];
        older.identifier = @"porthole.00000000-0000-0000-0000-000000000000.17.1";
        older.title = @"Prior session";
        [center deliverNotification:older];
        [notifications userNotificationCenter:(id)center didActivateNotification:(id)click(older)];
        assert(activation.count == 6 && activation.lastID == 0 && !activation.lastDefault);
        assert(center.delivered.count == 1);

        [center deliverNotification:older];
        [notifications handleLaunchNotification:older];
        assert(activation.count == 7 && activation.lastID == 0 && !activation.lastDefault);
        [notifications userNotificationCenter:(id)center didActivateNotification:(id)click(unrelated)];
        assert(activation.count == 7);

        packet(client, show(@"notify_show", @98, @0, @"Dismiss without reading"));
        assert([(NSUserNotification *)center.delivered.lastObject soundName] == nil);
        [notifications reconcileDeliveredNotifications];
        [center removeDeliveredNotification:center.delivered.lastObject]; // native user dismissal
        [notifications reconcileDeliveredNotifications];
        assert(activation.dismissCount == 1 && activation.lastDismissedID == 98);
        assert(activation.count == 7); // no click/action or message read was synthesized
        [notifications reconcileDeliveredNotifications];
        assert(activation.dismissCount == 1);
        packet(client, show(@"notify_show", @99, @0, @"App closes this"));
        packet(client, @[@"notify_close", @99]);
        [notifications reconcileDeliveredNotifications];
        assert(activation.dismissCount == 1); // no dismissal echo for a Linux close

        // Never treat pending delivery as user dismissal, or resurrect a canceled one.
        center.delayDelivery = YES;
        packet(client, show(@"notify_show", @101, @0, @"Pending"));
        [notifications reconcileDeliveredNotifications];
        assert(activation.dismissCount == 1);
        packet(client, @[@"notify_close", @101]);
        NSUserNotification *late = [[center.pending.lastObject retain] autorelease];
        [center.pending removeAllObjects]; center.delayDelivery = NO;
        [center deliverNotification:late];
        [notifications reconcileDeliveredNotifications];
        assert(center.delivered.count == 1 && activation.dismissCount == 1);

        center.delayDelivery = YES;
        packet(client, show(@"notify_show", @102, @0, @"Pending original"));
        NSUserNotification *oldPending = [[center.pending.lastObject retain] autorelease];
        packet(client, show(@"notify_show", @102, @102, @"Pending replacement"));
        NSUserNotification *newPending = [[center.pending.lastObject retain] autorelease];
        [center.pending removeAllObjects]; center.delayDelivery = NO;
        [center deliverNotification:oldPending];
        assert(center.delivered.count == 1);
        [center deliverNotification:newPending];
        assert(center.delivered.count == 2);
        [center removeDeliveredNotification:center.delivered.lastObject];
        [notifications reconcileDeliveredNotifications];
        assert(activation.dismissCount == 2 && activation.lastDismissedID == 102);
        assert(activation.count == 7);

        // Forward privacy-filtered text verbatim, but do not copy it into diagnostic logs.
        FILE *capture = tmpfile(); assert(capture);
        int saved = dup(STDERR_FILENO); assert(saved >= 0);
        fflush(stderr); assert(dup2(fileno(capture), STDERR_FILENO) >= 0);
        NSMutableArray *privatePacket = [[show(@"notify_show", @104, @0, @"PRIVATE-BODY-MARKER") mutableCopy] autorelease];
        privatePacket[6] = @"PRIVATE-SENDER-MARKER";
        packet(client, privatePacket);
        fflush(stderr); assert(dup2(saved, STDERR_FILENO) >= 0); close(saved);
        rewind(capture); char diagnostic[4096] = {0}; fread(diagnostic, 1, sizeof diagnostic - 1, capture); fclose(capture);
        assert(strstr(diagnostic, "PRIVATE-SENDER-MARKER") == NULL && strstr(diagnostic, "PRIVATE-BODY-MARKER") == NULL);
        NSUserNotification *privateNote = center.delivered.lastObject;
        assert([privateNote.title isEqual:@"PRIVATE-SENDER-MARKER"] && [privateNote.informativeText isEqual:@"PRIVATE-BODY-MARKER"]);
        assert(privateNote.soundName == nil);
        packet(client, @[@"notify_close", @104]);

        // Navigation metadata is opaque and copy-on-delivery, so Notification
        // Center can carry the exact target into another viewer process.
        NSString *navigationTarget = @"{\"v\":1,\"opaque\":\"PRIVATE-NAVIGATION-MARKER\"}";
        packet(client, [show(@"notify_show", @119, @0, @"Navigate") arrayByAddingObjectsFromArray:
            @[@"", @[@"default", @"Open"], @{@"x-porthole-navigation-target": navigationTarget}]]);
        NSUserNotification *navigationNote = [[center.delivered.lastObject copy] autorelease];
        assert([navigationNote.userInfo[@"navigationTarget"] isEqual:navigationTarget]);
        assert(PortholeReplyTokenValid(navigationNote.userInfo[@"navigationRequest"]));
        packet(client, @[@"notify_close", @119]);

        NotificationCenter *laterCenter = [[[NotificationCenter alloc] init] autorelease];
        PortholeNotifications *laterNotes = [[[PortholeNotifications alloc] initWithCenter:(id)laterCenter] autorelease];
        laterNotes.delegate = activation;
        ClickedNotification *savedNavigationClick = click(navigationNote);
        NSUInteger beforeNavigationActions = activation.count;
        [laterNotes userNotificationCenter:(id)laterCenter didActivateNotification:(id)savedNavigationClick];
        assert(activation.navigationCount == 1 && [activation.navigationTarget isEqual:navigationTarget]);
        assert([activation.navigationRequest isEqual:navigationNote.userInfo[@"navigationRequest"]]);
        assert(activation.count == beforeNavigationActions); // no stale numeric default action
        [laterNotes userNotificationCenter:(id)laterCenter didActivateNotification:(id)savedNavigationClick];
        [laterNotes handleLaunchNotification:(id)savedNavigationClick];
        assert(activation.navigationCount == 1); // NC may deliver both launch and activation callbacks
        [laterNotes stop];

        [notifications showID:118 replaces:0 summary:@"Current" body:@"" defaultAction:YES replyToken:nil navigationTarget:navigationTarget];
        [notifications userNotificationCenter:(id)center didActivateNotification:(id)click(center.delivered.lastObject)];
        assert(activation.navigationCount == 2 && activation.count == beforeNavigationActions && activation.replyCount == 0);
        [notifications showID:117 replaces:0 summary:@"Old" body:@"" defaultAction:YES replyToken:nil navigationTarget:navigationTarget];
        ClickedNotification *staleNavigation = click(center.delivered.lastObject);
        [notifications showID:117 replaces:117 summary:@"New" body:@"" defaultAction:YES replyToken:nil navigationTarget:@"other opaque target"];
        [notifications userNotificationCenter:(id)center didActivateNotification:(id)staleNavigation];
        assert(activation.navigationCount == 2);
        [notifications userNotificationCenter:(id)center didActivateNotification:(id)click(center.delivered.lastObject)];
        assert(activation.navigationCount == 3 && [activation.navigationTarget isEqual:@"other opaque target"]);
        NSString *targetLimit = [@"é" stringByPaddingToLength:2048 withString:@"é" startingAtIndex:0];
        assert(PortholeNavigationTargetValid(targetLimit) && !PortholeNavigationTargetValid([targetLimit stringByAppendingString:@"é"]));
        unichar targetNul[] = {'a', 0, 'b'};
        assert(!PortholeNavigationTargetValid([NSString stringWithCharacters:targetNul length:3]));
        assert(!PortholeNavigationTargetValid(@""));

        // Capability + the exact inline action + a valid per-delivery token
        // are all required before Mavericks may offer a reply field.
        NSString *replyToken = @"0123456789abcdef0123456789abcdef";
        NSArray *replyActions = @[@"default", @"Open", @"inline-reply", @"Reply"];
        NSArray *replyNote = [show(@"notify_show", @120, @0, @"Reply eligible")
            arrayByAddingObjectsFromArray:@[@"", replyActions, @{@"x-porthole-reply-token": replyToken}]];
        packet(client, replyNote);
        assert(![(NSUserNotification *)center.delivered.lastObject hasReplyButton]);
        packet(client, @[@"hello", @{@"porthole.notification-replies": @YES}]);
        packet(client, replyNote);
        assert([(NSUserNotification *)center.delivered.lastObject hasReplyButton]);
        ClickedNotification *replied = click(center.delivered.lastObject);
        replied.simulatedActivation = NSUserNotificationActivationTypeReplied;
        replied.response = [[[NSAttributedString alloc] initWithString:@"  Reply 👋\nsecond line  "] autorelease];
        NSUInteger actionsBeforeReply = activation.count, dismissBeforeReply = activation.dismissCount;
        [notifications userNotificationCenter:(id)center didActivateNotification:(id)replied];
        assert(activation.replyCount == 1 && [activation.lastToken isEqual:replyToken]);
        assert([activation.lastText isEqual:@"  Reply 👋\nsecond line  "]);
        assert(activation.count == actionsBeforeReply && activation.dismissCount == dismissBeforeReply);
        [notifications userNotificationCenter:(id)center didActivateNotification:(id)replied];
        assert(activation.replyCount == 1); // never submit a token twice
        packet(client, @[@"notify_close", @120]);

        rds_callbacks replies = {0}; replies.ctx = notifications; replies.notify_reply_result = replyResult;
        ActionClient *resultClient = [[[ActionClient alloc] initWithSocketPath:@"/unused" callbacks:&replies] autorelease];
        resultClient.packets = [NSMutableArray array];
        packet(resultClient, @[@"notification-reply-result", @999, replyToken, @"accepted"]);
        packet(resultClient, @[@"notification-reply-result", @120, replyToken, @"invalid-status"]);
        assert(activation.recoveryCount == 0);
        packet(resultClient, @[@"notification-reply-result", @120, replyToken, @"accepted"]);
        assert(activation.recoveryCount == 0); // accepted means queued; no action or focus
        NSString *secondToken = @"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
        [notifications showID:121 replaces:0 summary:@"Reply" body:@"" defaultAction:YES replyToken:secondToken];
        [notifications userNotificationCenter:(id)center didActivateNotification:(id)reply(center.delivered.lastObject, @"Keep this rejected reply")];
        packet(resultClient, @[@"notification-reply-result", @121, secondToken, @"rejected"]);
        assert(activation.recoveryCount == 1 && [activation.lastText isEqual:@"Keep this rejected reply"]);
        packet(resultClient, @[@"notification-reply-result", @121, secondToken, @"unknown"]);
        assert(activation.recoveryCount == 1); // a duplicate ack cannot recover or send again

        // Even a newly delivered generation must not reuse an already-consumed token.
        NSUInteger sentReplies = activation.replyCount;
        [notifications showID:122 replaces:0 summary:@"Reused token" body:@"" defaultAction:YES replyToken:replyToken];
        [notifications userNotificationCenter:(id)center didActivateNotification:(id)reply(center.delivered.lastObject, @"Do not resend")];
        assert(activation.replyCount == sentReplies && activation.recoveryCount == 2);

        // Invalid typed text is never sent and a reply activation cannot later
        // turn into a synthetic native dismissal.
        NSUInteger beforeInvalid = activation.replyCount;
        NSUInteger beforeInvalidDismiss = activation.dismissCount;
        [notifications showID:123 replaces:0 summary:@"Invalid text" body:@"" defaultAction:YES
                   replyToken:@"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"];
        NSUserNotification *invalidNote = center.delivered.lastObject;
        [notifications userNotificationCenter:(id)center didActivateNotification:(id)reply(invalidNote, @" \n\t")];
        [center removeDeliveredNotification:invalidNote];
        [notifications reconcileDeliveredNotifications];
        assert(activation.replyCount == beforeInvalid && activation.dismissCount == beforeInvalidDismiss);

        // Same-ID replacement while typing preserves the old text but cannot
        // send it against either the old token or the new generation.
        [notifications showID:124 replaces:0 summary:@"Old" body:@"" defaultAction:YES
                   replyToken:@"cccccccccccccccccccccccccccccccc"];
        ClickedNotification *staleReply = reply(center.delivered.lastObject, @"Text from replaced alert");
        [notifications showID:124 replaces:124 summary:@"New" body:@"" defaultAction:YES
                   replyToken:@"dddddddddddddddddddddddddddddddd"];
        NSUInteger beforeStale = activation.replyCount, beforeStaleRecovery = activation.recoveryCount;
        [notifications userNotificationCenter:(id)center didActivateNotification:(id)staleReply];
        assert(activation.replyCount == beforeStale && activation.recoveryCount == beforeStaleRecovery + 1);
        assert([activation.lastText isEqual:@"Text from replaced alert"]);
        [notifications userNotificationCenter:(id)center didActivateNotification:(id)staleReply];
        assert(activation.recoveryCount == beforeStaleRecovery + 1);
        assert(center.delivered.count == 2); // unrelated + the replacement are intact
        [notifications userNotificationCenter:(id)center didActivateNotification:(id)reply(center.delivered.lastObject, @"New generation reply")];
        assert(activation.replyCount == beforeStale + 1);
        packet(resultClient, @[@"notification-reply-result", @124, @"dddddddddddddddddddddddddddddddd", @"unknown"]);
        assert([activation.lastStatus isEqual:@"unknown"] && [activation.lastText isEqual:@"New generation reply"]);

        // An alert from an earlier process can open the app safely, but its
        // numeric ID is never a reply destination in this connection.
        ClickedNotification *oldReply = reply(older, @"Old session text");
        NSUInteger beforeOldActions = activation.count;
        beforeStale = activation.replyCount;
        [notifications userNotificationCenter:(id)center didActivateNotification:(id)oldReply];
        assert(activation.replyCount == beforeStale && [activation.lastText isEqual:@"Old session text"]);
        assert(activation.count == beforeOldActions + 1 && activation.lastID == 0 && !activation.lastDefault);
        [notifications userNotificationCenter:(id)center didActivateNotification:(id)oldReply];
        assert(activation.count == beforeOldActions + 1);

        NSString *limit = [@"é" stringByPaddingToLength:32768 withString:@"é" startingAtIndex:0];
        NSString *oversize = [limit stringByAppendingString:@"é"];
        unichar nulChars[] = {'a', 0, 'b'};
        NSString *nulText = [NSString stringWithCharacters:nulChars length:3];
        assert(PortholeReplyTextValid(limit) && !PortholeReplyTextValid(oversize));
        assert(!PortholeReplyTextValid(nulText) && !PortholeReplyTextValid(@" \t\n"));
        for (NSString *invalid in @[oversize, nulText]) {
            [notifications showID:125 replaces:0 summary:@"Invalid" body:@"" defaultAction:YES
                       replyToken:@"eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"];
            beforeStale = activation.replyCount;
            [notifications userNotificationCenter:(id)center didActivateNotification:(id)reply(center.delivered.lastObject, invalid)];
            assert(activation.replyCount == beforeStale && [activation.lastText isEqual:invalid]);
        }

        // Expiry and disconnect preserve the exact text once and never submit
        // again. Move only the external-clock value in this focused fixture.
        [notifications showID:126 replaces:0 summary:@"Timeout" body:@"" defaultAction:NO
                   replyToken:@"ffffffffffffffffffffffffffffffff"];
        [notifications userNotificationCenter:(id)center didActivateNotification:(id)reply(center.delivered.lastObject, @"Lost acknowledgment")];
        NSMutableDictionary *pendingReplies = [notifications valueForKey:@"pendingReplies"];
        NSMutableDictionary *expired = [[pendingReplies[@"ffffffffffffffffffffffffffffffff"] mutableCopy] autorelease];
        expired[@"deadline"] = [NSDate distantPast];
        pendingReplies[@"ffffffffffffffffffffffffffffffff"] = expired;
        beforeStaleRecovery = activation.recoveryCount;
        [notifications reconcileDeliveredNotifications];
        assert(activation.recoveryCount == beforeStaleRecovery + 1 && [activation.lastStatus isEqual:@"unknown"]);
        assert([activation.lastText isEqual:@"Lost acknowledgment"]);
        [notifications reconcileDeliveredNotifications];
        assert(activation.recoveryCount == beforeStaleRecovery + 1);
        [notifications showID:127 replaces:0 summary:@"Disconnect" body:@"" defaultAction:NO
                   replyToken:@"11111111111111111111111111111111"];
        [notifications userNotificationCenter:(id)center didActivateNotification:(id)reply(center.delivered.lastObject, @"Disconnected text")];
        beforeStale = activation.replyCount;
        [notifications recoverPendingReplies];
        assert([activation.lastText isEqual:@"Disconnected text"] && [activation.lastStatus isEqual:@"unknown"]);
        assert(activation.replyCount == beforeStale);

        // Unsupported or malformed capability/action/token combinations stay
        // ordinary notifications. Hints may use byte keys, like actual rencode.
        for (id token in @[@"", @"0123456789abcdef0123456789abcdeF", @"short", @7]) {
            NSArray *badTokenNote = [show(@"notify_show", @128, @0, @"") arrayByAddingObjectsFromArray:
                @[@"", replyActions, @{@"x-porthole-reply-token": token}]];
            packet(client, badTokenNote);
            assert(![(NSUserNotification *)center.delivered.lastObject hasReplyButton]);
        }
        for (id actions in @[@[@"inline-reply"], @[@"default", @"Open"], @[@"inline-reply", @7], @{}]) {
            packet(client, [show(@"notify_show", @128, @0, @"") arrayByAddingObjectsFromArray:
                @[@"", actions, @{@"x-porthole-reply-token": replyToken}]]);
            assert(![(NSUserNotification *)center.delivered.lastObject hasReplyButton]);
        }
        packet(client, [show(@"notify_show", @128, @0, @"") arrayByAddingObjectsFromArray:
            @[@"", replyActions, @{[@"x-porthole-reply-token" dataUsingEncoding:NSUTF8StringEncoding]: [replyToken dataUsingEncoding:NSUTF8StringEncoding]}]]);
        assert([(NSUserNotification *)center.delivered.lastObject hasReplyButton]);
        for (id capability in @[@NO, @"true", @2]) {
            packet(client, @[@"hello", @{@"porthole.notification-replies": capability}]);
            packet(client, replyNote);
            assert(![(NSUserNotification *)center.delivered.lastObject hasReplyButton]);
        }
        packet(client, @[@"hello", @{}]);
        packet(client, replyNote);
        assert(![(NSUserNotification *)center.delivered.lastObject hasReplyButton]);

        rds_callbacks empty = {0};
        ActionClient *sender = [[[ActionClient alloc] initWithSocketPath:@"/unused" callbacks:&empty] autorelease];
        sender.packets = [NSMutableArray array];
        rds_notification_action((rds_session *)sender, 96, "default");
        assert([sender.packets isEqual:(@[@[@"notification-action", @96, @"default"]])]);
        rds_notification_action((rds_session *)sender, 0, "default");
        rds_notification_action((rds_session *)sender, 96, NULL);
        assert(sender.packets.count == 1);
        rds_notification_close((rds_session *)sender, 96, 2);
        assert([sender.packets.lastObject isEqual:(@[@"notification-close", @96, @2, @"dismissed"])]);
        rds_notification_close((rds_session *)sender, 0, 2);
        rds_notification_close((rds_session *)sender, 96, 0);
        assert(sender.packets.count == 2);
        // The outgoing wire keeps every typed byte; nothing sends without the
        // advertised extension. A duplicate request never becomes a second send.
        rds_notification_reply((rds_session *)sender, 1, "22222222222222222222222222222222", "unsupported");
        assert(sender.packets.count == 2);
        packet(sender, @[@"hello", @{@"porthole.notification-replies": @YES}]);
        [sender.packets removeAllObjects];
        rds_notification_reply((rds_session *)sender, 140, [replyToken UTF8String], "  PRIVATE-REPLY-MARKER 👋\nline 2  ");
        assert([sender.packets isEqual:(@[@[@"notification-reply", @140, replyToken, @"  PRIVATE-REPLY-MARKER 👋\nline 2  "]])]);
        rds_notification_reply((rds_session *)sender, 140, [replyToken UTF8String], "duplicate");
        rds_notification_reply((rds_session *)sender, 0, [secondToken UTF8String], "invalid id");
        rds_notification_reply((rds_session *)sender, 140, "UPPERCASE0123456789abcdef01234567", "bad token");
        rds_notification_reply((rds_session *)sender, 140, [secondToken UTF8String], " \n\t");
        rds_notification_reply((rds_session *)sender, 140, [secondToken UTF8String], [oversize UTF8String]);
        assert(sender.packets.count == 1);
        rds_notification_reply((rds_session *)sender, 141, [secondToken UTF8String], [limit UTF8String]);
        assert(sender.packets.count == 2 && [sender.packets.lastObject[3] isEqual:limit]);

        NSMutableDictionary *navWire = [NSMutableDictionary dictionaryWithObject:[NSMutableArray array] forKey:@"results"];
        rds_callbacks navCallbacks = {0}; navCallbacks.ctx = navWire;
        navCallbacks.notification_navigation_available = navigationAvailable;
        navCallbacks.notification_navigation_result = navigationResult;
        ActionClient *navClient = [[[ActionClient alloc] initWithSocketPath:@"/unused" callbacks:&navCallbacks] autorelease];
        navClient.packets = [NSMutableArray array];
        packet(navClient, @[@"hello", @{@"porthole.notification-navigation": @YES}]);
        assert([navWire[@"hellos"] unsignedIntegerValue] == 1 && [navWire[@"available"] boolValue]);

        [navClient.packets removeAllObjects];
        NSString *navRequest = @"99999999999999999999999999999999";
        rds_notification_navigate((rds_session *)navClient, [navRequest UTF8String], [navigationTarget UTF8String]);
        assert([navClient.packets isEqual:(@[@[@"notification-navigate", navRequest, navigationTarget]])]);
        rds_notification_navigate((rds_session *)navClient, [navRequest UTF8String], "changed target");
        rds_notification_navigate((rds_session *)navClient, "bad-request", "opaque target");
        rds_notification_navigate((rds_session *)navClient, "88888888888888888888888888888888", "");
        assert(navClient.packets.count == 1);
        for (NSString *status in @[@"opened", @"not-found", @"profile-mismatch", @"unsupported", @"unavailable", @"unknown", @"canceled"])
            packet(navClient, @[@"notification-navigation-result", navRequest, status]);
        assert([navWire[@"results"] count] == 7);
        assert([((NSArray *)navWire[@"results"])[0] isEqual:(@[navRequest, @"opened"])]);
        for (NSArray *malformed in @[@[@"notification-navigation-result"],
             @[@"notification-navigation-result", @7, @"opened"],
             @[@"notification-navigation-result", @"bad-request", @"opened"],
             @[@"notification-navigation-result", navRequest, @"not-ready"],
             @[@"notification-navigation-result", navRequest, @"opened", @1]]) packet(navClient, malformed);
        assert([navWire[@"results"] count] == 7);
        for (id cap in @[@NO, @"true", @2]) {
            packet(navClient, @[@"hello", @{@"porthole.notification-navigation": cap}]);
            assert(![navWire[@"available"] boolValue]);
        }
        [navClient.packets removeAllObjects];
        rds_notification_navigate((rds_session *)navClient, "77777777777777777777777777777777", "opaque");
        assert(navClient.packets.count == 0);
        assert([((NSArray *)navWire[@"results"]).lastObject isEqual:(@[@"77777777777777777777777777777777", @"unsupported"])]);

        // Actual shell delegate: latest intent queues during startup and
        // prepare. Only NAV hello may send it, and superseded results do nothing.
        NavigationAppDelegate *navApp = [[NavigationAppDelegate alloc] initWithHeldLaunch:nil held:0 hostScreenState:nil];
        NavigationWindow *navigationWindow = [[[NavigationWindow alloc] init] autorelease];
        [navApp setValue:[NSMutableDictionary dictionaryWithObject:navigationWindow forKey:@151] forKey:@"windows"];
        [navApp setValue:@151 forKey:@"mainWid"];
        [navApp notifications:nil resumeTarget:@"old target" request:@"10101010101010101010101010101010"];
        [navApp notifications:nil resumeTarget:navigationTarget request:navRequest];
        assert(navApp.navigationSent.count == 0);
        cb_notification_navigation_available(navApp, 1);
        assert([navApp.navigationSent isEqual:(@[@[navRequest, navigationTarget]])]);
        cb_notification_navigation_result(navApp, "10101010101010101010101010101010", "unknown");
        assert(navApp.fallbackOpened == 0);
        cb_notification_navigation_result(navApp, "10101010101010101010101010101010", "opened");
        assert(navigationWindow.frontCount == 0);
        cb_notification_navigation_result(navApp, [navRequest UTF8String], "opened");
        assert(navApp.fallbackOpened == 0 && navigationWindow.frontCount == 1);
        [navApp notifications:nil resumeTarget:@"missing target" request:@"20202020202020202020202020202020"];
        cb_notification_navigation_result(navApp, "20202020202020202020202020202020", "not-found");
        assert(navApp.fallbackOpened == 1);
        [navApp release];
        navApp = [[NavigationAppDelegate alloc] initWithHeldLaunch:nil held:0 hostScreenState:nil];
        [navApp setValue:@YES forKey:@"preparing"];
        [navApp notifications:nil resumeTarget:navigationTarget request:navRequest];
        assert([[navApp valueForKey:@"openAfterPrepare"] boolValue] && navApp.navigationSent.count == 0);
        NSUInteger beforeDetached = detachedCount;
        [navApp launchSessionPrepared:nil];
        assert(detachedCount == beforeDetached + 1);
        assert([recordedDetached.lastObject isEqual:navigationTarget] && [recordedDetached[recordedDetached.count - 2] isEqual:navRequest]);
        assert([recordedDetached[2] rangeOfString:@"--notification-navigation"].location != NSNotFound);
        [navApp release];
        navApp = [[NavigationAppDelegate alloc] initWithHeldLaunch:nil held:0 hostScreenState:nil];
        [navApp notifications:nil resumeTarget:navigationTarget request:navRequest];
        beforeDetached = detachedCount;
        [navApp sessionDisconnected];
        [navApp sessionDisconnected];
        assert(detachedCount == beforeDetached + 1 && [recordedDetached.lastObject isEqual:navigationTarget]);
        [navApp release];

        // Quit and disconnect cannot release unconfirmed text before the user
        // closes its recovery window; neither path ever retries the request.
        for (NSNumber *disconnect in @[@NO, @YES]) {
            NotificationCenter *lifecycleCenter = [[[NotificationCenter alloc] init] autorelease];
            PortholeNotifications *lifecycleNotes = [[[PortholeNotifications alloc] initWithCenter:(id)lifecycleCenter] autorelease];
            RecoveryLifecycleDelegate *lifecycle = [[RecoveryLifecycleDelegate alloc] initWithHeldLaunch:nil held:0 hostScreenState:nil];
            [lifecycle setValue:lifecycleNotes forKey:@"notifications"];
            lifecycleNotes.delegate = lifecycle;
            [lifecycleNotes showID:150 replaces:0 summary:@"" body:@"" defaultAction:NO replyToken:replyToken];
            [lifecycleNotes userNotificationCenter:(id)lifecycleCenter didActivateNotification:(id)reply(lifecycleCenter.delivered.lastObject, @"Preserve across teardown")];
            assert(lifecycle.replies == 1 && lifecycle.recoveries == 0);
            if (disconnect.boolValue) [lifecycle sessionDisconnected];
            assert([lifecycle applicationShouldTerminate:nil] == NSTerminateCancel);
            assert(lifecycle.replies == 1 && lifecycle.recoveries == 1 && [lifecycle.recoveredText isEqual:@"Preserve across teardown"]);
            id recovery = [[lifecycle valueForKey:@"replyRecoveryWindows"] anyObject];
            [lifecycle replyRecoveryClosed:recovery];
            assert([lifecycle applicationShouldTerminate:nil] == NSTerminateNow);
            lifecycleNotes.delegate = nil;
            [lifecycle release];
        }

        // Menu selections are scoped to the exact delivered generation.
        [notifications showID:201 replaces:0 summary:@"Synthetic sender" body:@"" defaultAction:YES];
        [notifications setActions:@[@"default",@"Open",@"inline-reply",@"Reply",@"read",@"Mark as Read"] imageData:nil forID:201];
        NSMenu *actionsMenu = [notifications actionsMenu];
        assert(actionsMenu.numberOfItems == 1);
        NSMenuItem *readItem = [[actionsMenu itemAtIndex:0].submenu itemAtIndex:0];
        assert([readItem.title isEqual:@"Mark as Read"]);
        [notifications showID:201 replaces:0 summary:@"Replacement" body:@"" defaultAction:YES];
        [notifications invokeAction:readItem];
        assert(activation.customCount == 0);
        [notifications setActions:@[@"read",@"Mark as Read"] imageData:nil forID:201];
        readItem = [[[[notifications actionsMenu] itemAtIndex:0] submenu] itemAtIndex:0];
        [notifications invokeAction:readItem]; [notifications invokeAction:readItem];
        assert(activation.customCount == 1 && activation.lastID == 201 && [activation.customAction isEqual:@"read"]);
        assert([notifications actionsMenu].numberOfItems == 0);
        for (NSArray *bad in @[@[@"read"], @[@"read",@"Read",@"read",@"Again"],@[@"",@"Empty"],@[@"read",@"bad\0label"]]) {
            [notifications showID:202 replaces:0 summary:@"Bad" body:@"" defaultAction:YES];
            [notifications setActions:bad imageData:nil forID:202];
            assert([notifications actionsMenu].numberOfItems == 0);
        }
        [notifications showID:203 replaces:0 summary:@"Dismissed while menu open" body:@"" defaultAction:YES];
        [notifications setActions:@[@"read",@"Mark as Read"] imageData:nil forID:203];
        NSMenuItem *dismissedItem=[[[[notifications actionsMenu] itemAtIndex:0] submenu] itemAtIndex:0];
        [center removeDeliveredNotification:center.delivered.lastObject];
        [notifications invokeAction:dismissedItem];
        assert(activation.customCount==1); // no timer/reconciliation tick between dismiss and selection

        // Decode real wire bytes before delivery; replacement without media clears it.
        NotificationCenter *imageCenter=[[[NotificationCenter alloc] init] autorelease];
        PortholeNotifications *imageNotes=[[[PortholeNotifications alloc] initWithCenter:(id)imageCenter] autorelease];
        PortholeAppDelegate *imageDelegate=[[PortholeAppDelegate alloc] initWithHeldLaunch:nil held:0 hostScreenState:nil];
        [imageDelegate setValue:imageNotes forKey:@"notifications"];
        rds_callbacks rich={0}; rich.ctx=imageDelegate; rich.notify_rich=cb_notify_rich;
        PortholeClient *richClient=[[[PortholeClient alloc] initWithSocketPath:@"/unused" callbacks:&rich] autorelease];
        NSBitmapImageRep *bitmap=[[[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL pixelsWide:2 pixelsHigh:2 bitsPerSample:8 samplesPerPixel:4 hasAlpha:YES isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:0 bitsPerPixel:0] autorelease];
        memset(bitmap.bitmapData,128,bitmap.bytesPerRow*2);
        NSData *png=[bitmap representationUsingType:NSPNGFileType properties:@{}];
        NSArray *richPacket=[show(@"notify_show",@250,@0,@"Preview") arrayByAddingObjectsFromArray:@[@"",@[@"read",@"Read"],@{@"x-porthole-image":png}]];
        packet(richClient,richPacket);
        assert([(NSUserNotification *)imageCenter.delivered.lastObject contentImage]!=nil);
        assert([imageNotes actionsMenu].numberOfItems==1);
        packet(richClient,show(@"notify_show",@250,@0,@"Privacy removed image"));
        assert(imageCenter.delivered.count==1 && [(NSUserNotification *)imageCenter.delivered.lastObject contentImage]==nil);
        [imageNotes stop]; [imageDelegate release];
        [notifications stop];
        [delegate release];
        [recordedDetached release]; recordedDetached = nil;
        puts("test_notifications: OK");
    }
    return 0;
}
