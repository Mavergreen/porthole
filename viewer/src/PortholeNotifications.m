#import "PortholeNotifications.h"
#include <string.h>

static BOOL RightToLeftLetter(unichar c) {
    return (c >= 0x0590 && c <= 0x08FF) || (c >= 0xFB1D && c <= 0xFDFF) || (c >= 0xFE70 && c <= 0xFEFF);
}

static BOOL StrongLetter(unichar c) {
    return RightToLeftLetter(c) || [[NSCharacterSet letterCharacterSet] characterIsMember:c];
}

NSString *PortholeLegacyBidi(NSString *text) {
    if (!text || [text rangeOfCharacterFromSet:[NSCharacterSet characterSetWithRange:NSMakeRange(0x2066, 4)]].location == NSNotFound)
        return text;
    NSUInteger length = text.length;
    unichar *chars = malloc(length * sizeof(unichar));
    if (!chars) return text;
    [text getCharacters:chars range:NSMakeRange(0, length)];
    for (NSUInteger i = 0; i < length; i++) {
        switch (chars[i]) {
        case 0x2066: chars[i] = 0x202A; break;   // LRI -> LRE
        case 0x2067: chars[i] = 0x202B; break;   // RLI -> RLE
        case 0x2069: chars[i] = 0x202C; break;   // PDI -> PDF
        case 0x2068: {                            // FSI -> by its first strong letter
            BOOL rtl = NO;
            for (NSUInteger j = i + 1; j < length && chars[j] != 0x2069; j++)
                if (StrongLetter(chars[j])) { rtl = RightToLeftLetter(chars[j]); break; }
            chars[i] = rtl ? 0x202B : 0x202A;
            break;
        }
        }
    }
    NSString *legacy = [NSString stringWithCharacters:chars length:length];
    free(chars);
    return legacy;
}

@implementation PortholeNotifications {
    NSUserNotificationCenter *_center;
    NSMutableDictionary *_notifications;
    NSMutableSet *_delivered;
    NSMutableDictionary *_actions;
    NSMutableSet *_canceled;
    NSMutableDictionary *_pendingReplies;
    NSMutableSet *_handledReplies;
    NSMutableSet *_usedReplyTokens;
    NSMutableSet *_handledNavigationRequests;
    NSString *_prefix;
    uint64_t _generation;
    NSTimer *_timer;
    BOOL _stopped;
}
- (instancetype)initWithCenter:(NSUserNotificationCenter *)center {
    if ((self = [super init])) {
        _center = [center retain];
        _center.delegate = self;
        _notifications = [[NSMutableDictionary alloc] init];
        _actions = [[NSMutableDictionary alloc] init];
        _delivered = [[NSMutableSet alloc] init];
        _canceled = [[NSMutableSet alloc] init];
        _pendingReplies = [[NSMutableDictionary alloc] init];
        _handledReplies = [[NSMutableSet alloc] init];
        _usedReplyTokens = [[NSMutableSet alloc] init];
        _handledNavigationRequests = [[NSMutableSet alloc] init];
        _prefix = [[[NSUUID UUID] UUIDString] copy];
    }
    return self;
}
- (void)updateTimer {
    BOOL needed = !_stopped && (_notifications.count || _canceled.count || _pendingReplies.count);
    if (!needed) { [_timer invalidate]; [_timer release]; _timer = nil; }
    else if (!_timer) {
        _timer = [[NSTimer timerWithTimeInterval:0.5 target:self selector:@selector(reconcileDeliveredNotifications)
                                      userInfo:nil repeats:YES] retain];
        [[NSRunLoop mainRunLoop] addTimer:_timer forMode:NSRunLoopCommonModes];
    }
}
- (NSNumber *)keyForNotification:(NSUserNotification *)note {
    for (NSNumber *key in [_notifications allKeys])
        if ([((NSUserNotification *)_notifications[key]).identifier isEqual:note.identifier]) return key;
    return nil;
}
- (void)showID:(uint32_t)nid replaces:(uint32_t)replaces summary:(NSString *)summary body:(NSString *)body defaultAction:(BOOL)hasDefault {
    [self showID:nid replaces:replaces summary:summary body:body defaultAction:hasDefault replyToken:nil];
}
- (void)showID:(uint32_t)nid replaces:(uint32_t)replaces summary:(NSString *)summary body:(NSString *)body defaultAction:(BOOL)hasDefault replyToken:(NSString *)token {
    [self showID:nid replaces:replaces summary:summary body:body defaultAction:hasDefault replyToken:token navigationTarget:nil];
}
- (void)showID:(uint32_t)nid replaces:(uint32_t)replaces summary:(NSString *)summary body:(NSString *)body defaultAction:(BOOL)hasDefault replyToken:(NSString *)token navigationTarget:(NSString *)target {
    [self showID:nid replaces:replaces summary:summary body:body defaultAction:hasDefault replyToken:token navigationTarget:target actions:nil imageData:nil];
}
- (void)showID:(uint32_t)nid replaces:(uint32_t)replaces summary:(NSString *)summary body:(NSString *)body defaultAction:(BOOL)hasDefault replyToken:(NSString *)token navigationTarget:(NSString *)target actions:(NSArray *)actions imageData:(NSData *)image {
    if (_stopped) return;
    [self closeID:nid];
    if (replaces && replaces != nid) [self closeID:replaces];
    NSUserNotification *note = [[[NSUserNotification alloc] init] autorelease];
    // A queued click on a replaced alert must not activate a newer delivery
    // that happens to reuse its Linux ID.
    note.identifier = [NSString stringWithFormat:@"porthole.%@.%u.%llu", _prefix, nid, (unsigned long long)++_generation];
    note.title = summary.length ? PortholeLegacyBidi(summary) : [[NSProcessInfo processInfo] processName];
    note.informativeText = PortholeLegacyBidi(body); // the app has already applied its preview/privacy setting
    note.soundName = nil;       // sound belongs to the app's audio/preference, never play a second tone
    note.userInfo = @{@"porthole": @YES, @"porthole.session": _prefix, @"defaultAction": @(hasDefault)};
    if (PortholeReplyTokenValid(token)) {
        note.hasReplyButton = YES;
        note.responsePlaceholder = @"Reply";
        NSMutableDictionary *info = [[note.userInfo mutableCopy] autorelease];
        info[@"replyToken"] = token;
        note.userInfo = info;
    }
    if (PortholeNavigationTargetValid(target)) {
        NSMutableDictionary *info = [[note.userInfo mutableCopy] autorelease];
        info[@"navigationTarget"] = target;
        info[@"navigationRequest"] = [[[[NSUUID UUID] UUIDString] stringByReplacingOccurrencesOfString:@"-" withString:@""] lowercaseString];
        note.userInfo = info;
    }
    _notifications[@(nid)] = note;
    [self setActions:actions imageData:image forID:nid];
    [self updateTimer];
    [_center deliverNotification:note];
}
- (void)setActions:(NSArray *)actions imageData:(NSData *)image forID:(uint32_t)nid {
    NSUserNotification *note = _notifications[@(nid)];
    if (_stopped || !note) return;
    note.contentImage = nil;
    if ([image isKindOfClass:[NSData class]] && image.length>=33 && image.length<=262144) {
        const unsigned char *b=image.bytes;
        const unsigned char header[]={137,80,78,71,13,10,26,10,0,0,0,13,73,72,68,82};
        uint32_t width=((uint32_t)b[16]<<24)|((uint32_t)b[17]<<16)|((uint32_t)b[18]<<8)|b[19];
        uint32_t height=((uint32_t)b[20]<<24)|((uint32_t)b[21]<<16)|((uint32_t)b[22]<<8)|b[23];
        if (!memcmp(b,header,sizeof(header)) && width && width<=256 && height && height<=256) {
            NSBitmapImageRep *rep=[NSBitmapImageRep imageRepWithData:image];
            if (rep && rep.pixelsWide==width && rep.pixelsHigh==height) {
                NSImage *picture=[[[NSImage alloc] initWithSize:NSMakeSize(width,height)] autorelease];
                [picture addRepresentation:rep]; note.contentImage=picture;
            }
        }
    }
    [_actions removeObjectForKey:@(nid)];
    BOOL valid = [actions isKindOfClass:[NSArray class]] && actions.count <= 32 && actions.count % 2 == 0;
    NSMutableSet *seen = [NSMutableSet set];
    NSMutableArray *custom = [NSMutableArray array];
    if (valid) for (NSUInteger i=0;i<actions.count;i+=2) {
        id key=actions[i], label=actions[i+1];
        if (![key isKindOfClass:[NSString class]] || ![label isKindOfClass:[NSString class]] ||
            ![key length] || ![label length] || [key lengthOfBytesUsingEncoding:NSUTF8StringEncoding]>128 ||
            [label lengthOfBytesUsingEncoding:NSUTF8StringEncoding]>256 || [seen containsObject:key] ||
            [key rangeOfString:[NSString stringWithFormat:@"%C",(unichar)0]].location!=NSNotFound ||
            [label rangeOfString:[NSString stringWithFormat:@"%C",(unichar)0]].location!=NSNotFound) { valid=NO; break; }
        [seen addObject:key];
        if (![key isEqual:@"default"] && ![key isEqual:@"inline-reply"]) [custom addObjectsFromArray:@[key,label]];
    }
    if (valid && custom.count) _actions[@(nid)] = custom;
}
- (NSMenu *)actionsMenu {
    NSMenu *menu = [[[NSMenu alloc] initWithTitle:@"Notifications"] autorelease];
    [menu setAutoenablesItems:NO];
    if (_stopped) return menu;
    NSUInteger count=0;
    for (NSNumber *key in [[_actions allKeys] sortedArrayUsingSelector:@selector(compare:)]) {
        NSUserNotification *note=_notifications[key];
        if (!note || ++count>32) continue;
        NSMenuItem *holder=[menu addItemWithTitle:note.title ?: @"Notification" action:NULL keyEquivalent:@""];
        NSMenu *sub=[[[NSMenu alloc] initWithTitle:note.title ?: @""] autorelease]; [sub setAutoenablesItems:NO];
        NSArray *actions=_actions[key];
        for (NSUInteger i=0;i<actions.count;i+=2) {
            NSMenuItem *item=[sub addItemWithTitle:actions[i+1] action:@selector(invokeAction:) keyEquivalent:@""];
            item.target=self; item.representedObject=@{@"id":key,@"generation":note.identifier,@"action":actions[i]};
        }
        holder.submenu=sub;
    }
    return menu;
}
- (void)invokeAction:(NSMenuItem *)item {
    [self reconcileDeliveredNotifications];
    NSDictionary *snapshot=item.representedObject;
    if (_stopped || ![snapshot isKindOfClass:[NSDictionary class]]) return;
    NSNumber *key=snapshot[@"id"]; NSString *action=snapshot[@"action"];
    NSUserNotification *note=_notifications[key]; NSArray *actions=_actions[key];
    if (!note || ![note.identifier isEqual:snapshot[@"generation"]]) return;
    BOOL offered=NO;
    for (NSUInteger i=0;i<actions.count;i+=2) if ([actions[i] isEqual:action]) offered=YES;
    if (!offered || ![_delegate respondsToSelector:@selector(notifications:invokedID:action:)]) return;
    [self closeID:key.unsignedIntValue]; // consume before app code / I/O
    [_delegate notifications:self invokedID:key.unsignedIntValue action:action];
}
- (void)closeID:(uint32_t)nid {
    NSUserNotification *note = [[_notifications[@(nid)] retain] autorelease];
    if (!note) return;
    if (![_delivered containsObject:note.identifier]) [_canceled addObject:note.identifier];
    [_notifications removeObjectForKey:@(nid)];
    [_actions removeObjectForKey:@(nid)];
    [_delivered removeObject:note.identifier];
    [_center removeDeliveredNotification:note];
    [self updateTimer];
}
- (void)userNotificationCenter:(NSUserNotificationCenter *)center didDeliverNotification:(NSUserNotification *)note {
    (void)center;
    if (_stopped) return;
    if ([_canceled containsObject:note.identifier]) {
        // Closing an in-flight delivery must also remove a late native acknowledgment.
        [_center removeDeliveredNotification:note];
        [_canceled removeObject:note.identifier];
        [self updateTimer];
    } else if ([self keyForNotification:note]) [_delivered addObject:note.identifier];
}
- (void)reconcileDeliveredNotifications {
    if (_stopped) return;
    for (NSString *token in [_pendingReplies allKeys]) {
        NSDictionary *pending = _pendingReplies[token];
        if ([pending[@"deadline"] timeIntervalSinceNow] <= 0)
            [self replyResultID:[pending[@"nid"] unsignedIntValue] token:token status:@"unknown"];
    }
    NSMutableSet *present = [NSMutableSet set];
    for (NSUserNotification *note in _center.deliveredNotifications) {
        if (!note.identifier) continue;
        if ([_canceled containsObject:note.identifier]) {
            [_center removeDeliveredNotification:note];
            [_canceled removeObject:note.identifier];
        } else [present addObject:note.identifier];
    }
    for (NSNumber *key in [_notifications allKeys]) {
        NSUserNotification *note = _notifications[key];
        if ([present containsObject:note.identifier]) [_delivered addObject:note.identifier];
        else if ([_delivered containsObject:note.identifier]) {
            // The native user removed a delivered alert. This is not a message read or click.
            [_delivered removeObject:note.identifier];
            [_notifications removeObjectForKey:key];
            [_actions removeObjectForKey:key];
            if ([_delegate respondsToSelector:@selector(notifications:dismissedID:)])
                [_delegate notifications:self dismissedID:[key unsignedIntValue]];
        }
    }
    [self updateTimer];
}
- (void)recoverText:(NSString *)text status:(NSString *)status {
    if ([_delegate respondsToSelector:@selector(notifications:recoverReplyText:status:)])
        [_delegate notifications:self recoverReplyText:text status:status];
}
- (void)replyResultID:(uint32_t)nid token:(NSString *)token status:(NSString *)status {
    if (!PortholeReplyTokenValid(token) ||
        ![@[@"accepted", @"rejected", @"unknown", @"unsupported"] containsObject:status]) return;
    NSDictionary *pending = [[_pendingReplies[token] retain] autorelease];
    if (!pending || [pending[@"nid"] unsignedIntValue] != nid) return;
    [_pendingReplies removeObjectForKey:token];
    [self updateTimer];
    if (![status isEqual:@"accepted"]) [self recoverText:pending[@"text"] status:status];
}
- (void)handleReply:(NSUserNotification *)note key:(NSNumber *)key {
    if (!note.identifier || [_handledReplies containsObject:note.identifier]) return;
    [_handledReplies addObject:note.identifier];
    NSString *text = note.response.string;
    NSUserNotification *current = key ? [[_notifications[key] retain] autorelease] : nil;
    NSString *token = current.userInfo[@"replyToken"];
    if (current) [self closeID:[key unsignedIntValue]];
    if (!text.length) return;
    if (!current || !PortholeReplyTokenValid(token) || !PortholeReplyTextValid(text) ||
        [_usedReplyTokens containsObject:token] || ![_delegate respondsToSelector:@selector(notifications:repliedID:token:text:)]) {
        // Never silently discard text from a replaced alert or an old process.
        [self recoverText:text status:@"rejected"];
        return;
    }
    NSDictionary *pending = @{@"nid": key, @"text": text, @"deadline": [NSDate dateWithTimeIntervalSinceNow:120]};
    [_usedReplyTokens addObject:token];
    _pendingReplies[token] = pending;
    [self updateTimer];
    [_delegate notifications:self repliedID:[key unsignedIntValue] token:token text:text];
}
- (BOOL)resumeNotification:(NSUserNotification *)note {
    NSString *target = note.userInfo[@"navigationTarget"], *request = note.userInfo[@"navigationRequest"];
    if (!PortholeNavigationTargetValid(target) || !PortholeReplyTokenValid(request) ||
        ![_delegate respondsToSelector:@selector(notifications:resumeTarget:request:)]) return NO;
    if ([_handledNavigationRequests containsObject:request]) return YES;
    [_handledNavigationRequests addObject:request];
    [_delegate notifications:self resumeTarget:target request:request];
    return YES;
}
- (void)handleLaunchNotification:(NSUserNotification *)note {
    if (_stopped || !note) return;
    // The originating Linux session may no longer exist. The explicit launch intent
    // is still valid, but its old numeric ID is never valid in this new session.
    if (note.activationType == NSUserNotificationActivationTypeReplied) {
        if ([_handledReplies containsObject:note.identifier]) return;
        [self handleReply:note key:nil];
    } else if ([self resumeNotification:note]) {
        [_center removeDeliveredNotification:note];
        return;
    }
    [_center removeDeliveredNotification:note];
    [_delegate notifications:self activatedID:0 hasDefaultAction:NO];
}
- (void)userNotificationCenter:(NSUserNotificationCenter *)center didActivateNotification:(NSUserNotification *)note {
    (void)center;
    if (_stopped) return;
    if (note.activationType == NSUserNotificationActivationTypeReplied) {
        if (![note.identifier hasPrefix:@"porthole."]) return;
        NSNumber *replyKey = [self keyForNotification:note];
        if (!replyKey && ![note.identifier hasPrefix:[NSString stringWithFormat:@"porthole.%@.", _prefix]])
            [self handleLaunchNotification:note];
        else [self handleReply:note key:replyKey];
        return;
    }
    if ((note.activationType != NSUserNotificationActivationTypeContentsClicked &&
                    note.activationType != NSUserNotificationActivationTypeActionButtonClicked)) return;
    NSNumber *key = [self keyForNotification:note];
    if (key) {
        NSUserNotification *current = [[_notifications[key] retain] autorelease];
        BOOL hasDefault = [current.userInfo[@"defaultAction"] boolValue];
        [self closeID:[key unsignedIntValue]];
        if ([self resumeNotification:current]) return;
        [_delegate notifications:self activatedID:[key unsignedIntValue] hasDefaultAction:hasDefault];
    } else if ([note.identifier hasPrefix:@"porthole."] &&
               ![note.identifier hasPrefix:[NSString stringWithFormat:@"porthole.%@.", _prefix]]) {
        [self handleLaunchNotification:note];
    }
    // Same-session stale generations and unrelated alerts remain ignored.
}
- (void)recoverPendingReplies {
    for (NSString *token in [_pendingReplies allKeys]) {
        NSDictionary *pending = [[_pendingReplies[token] retain] autorelease];
        [_pendingReplies removeObjectForKey:token];
        [self recoverText:pending[@"text"] status:@"unknown"];
    }
    [self updateTimer];
}
- (void)stop {
    if (_stopped) return;
    _stopped = YES;
    [self recoverPendingReplies];
    if (_center.delegate == self) _center.delegate = nil;
}
- (void)dealloc {
    [self stop];
    [_actions release]; [_center release]; [_notifications release]; [_delivered release]; [_canceled release]; [_prefix release];
    [_pendingReplies release]; [_handledReplies release]; [_usedReplyTokens release]; [_handledNavigationRequests release];
    [super dealloc];
}
@end
