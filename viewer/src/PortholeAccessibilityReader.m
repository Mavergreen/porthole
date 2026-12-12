#import "PortholeAccessibilityReader.h"
#import "PortholeAccessibilityReduction.h"
#import <ApplicationServices/ApplicationServices.h>

// How long one element may take to answer one question; and the group one of a check's heavy
// attributes, which the viewer builds when asked (a whole window's inside snapshot, a long log).
static const float PortholeReaderTimeout = 2, PortholeReaderHeavyTimeout = 30;
// How long the service's snapshot is waited for while "pending", and how often it is asked again.
static const NSTimeInterval PortholeReaderLinuxWait = 10, PortholeReaderLinuxPoll = 0.25;
// How long one window's walk may take before what is left is left out.
static const NSTimeInterval PortholeReaderWalkLimit = 120;

static NSString *const PortholeCheckModeAttribute = @"PortholeCheckMode";

#pragma mark Asking through the AX API

id PortholeReaderFoundationValue(CFTypeRef value) {
    if (!value) return nil;
    CFTypeID type = CFGetTypeID(value);
    if (type == AXValueGetTypeID()) {
        AXValueRef v = (AXValueRef)value;
        switch (AXValueGetType(v)) {
        case kAXValueCGPointType: {
            CGPoint p;
            return AXValueGetValue(v, kAXValueCGPointType, &p) ? [NSValue valueWithPoint:NSPointFromCGPoint(p)] : nil;
        }
        case kAXValueCGSizeType: {
            CGSize s;
            return AXValueGetValue(v, kAXValueCGSizeType, &s) ? [NSValue valueWithSize:NSSizeFromCGSize(s)] : nil;
        }
        case kAXValueCGRectType: {
            CGRect r;
            return AXValueGetValue(v, kAXValueCGRectType, &r) ? [NSValue valueWithRect:NSRectFromCGRect(r)] : nil;
        }
        case kAXValueCFRangeType: {
            CFRange r;
            if (!AXValueGetValue(v, kAXValueCFRangeType, &r)) return nil;
            return [NSValue valueWithRange:NSMakeRange(r.location < 0 ? NSNotFound : (NSUInteger)r.location,
                                                       r.length < 0 ? 0 : (NSUInteger)r.length)];
        }
        default:
            return nil;   // an error, or nothing
        }
    }
    if (type == AXUIElementGetTypeID()) AXUIElementSetMessagingTimeout((AXUIElementRef)value, PortholeReaderTimeout);
    if (type == CFArrayGetTypeID()) {
        NSMutableArray *items = [NSMutableArray array];
        for (id item in (NSArray *)value) {
            id converted = PortholeReaderFoundationValue((CFTypeRef)item);
            if (converted) [items addObject:converted];
        }
        return items;
    }
    return [[(id)value retain] autorelease];
}

@interface PortholeReaderAXAsker : NSObject <PortholeReaderAsking>
@end

@implementation PortholeReaderAXAsker {
    NSUInteger _timeouts;
}
- (void)note:(AXError)error {
    if (error == kAXErrorCannotComplete) _timeouts++;
}
- (NSUInteger)timeouts { return _timeouts; }
- (NSArray *)attributeNamesOf:(id)element {
    CFArrayRef names = NULL;
    AXError error = AXUIElementCopyAttributeNames((AXUIElementRef)element, &names);
    [self note:error];
    if (error != kAXErrorSuccess || !names) return nil;
    return [(NSArray *)names autorelease];
}
- (NSArray *)valuesOf:(id)element attributes:(NSArray *)attributes {
    NSMutableArray *answers = [NSMutableArray array];
    CFArrayRef values = NULL;
    AXError error = attributes.count
        ? AXUIElementCopyMultipleAttributeValues((AXUIElementRef)element, (CFArrayRef)attributes, 0, &values)
        : kAXErrorNoValue;
    [self note:error];
    for (NSUInteger i = 0; i < attributes.count; i++) {
        CFTypeRef value = error == kAXErrorSuccess && values && i < (NSUInteger)CFArrayGetCount(values)
            ? CFArrayGetValueAtIndex(values, (CFIndex)i) : NULL;
        if (value && CFGetTypeID(value) == AXValueGetTypeID() && AXValueGetType((AXValueRef)value) == kAXValueAXErrorType) {
            AXError each;
            if (AXValueGetValue((AXValueRef)value, kAXValueAXErrorType, &each)) [self note:each];
        }
        [answers addObject:PortholeReaderFoundationValue(value) ?: [NSNull null]];
    }
    if (values) CFRelease(values);
    return answers;
}
- (id)valueOf:(id)element attribute:(NSString *)attribute {
    CFTypeRef value = NULL;
    BOOL heavy = [PortholeAccessibilityHeavyAttributes() containsObject:attribute];
    if (heavy) AXUIElementSetMessagingTimeout((AXUIElementRef)element, PortholeReaderHeavyTimeout);
    AXError error = AXUIElementCopyAttributeValue((AXUIElementRef)element, (CFStringRef)attribute, &value);
    if (heavy) AXUIElementSetMessagingTimeout((AXUIElementRef)element, PortholeReaderTimeout);
    [self note:error];
    if (error != kAXErrorSuccess || !value) return nil;
    id answer = PortholeReaderFoundationValue(value);
    CFRelease(value);
    return answer;
}
- (BOOL)isSettable:(NSString *)attribute of:(id)element {
    Boolean settable = false;
    AXError error = AXUIElementIsAttributeSettable((AXUIElementRef)element, (CFStringRef)attribute, &settable);
    [self note:error];
    return error == kAXErrorSuccess && settable;
}
- (NSArray *)actionNamesOf:(id)element {
    CFArrayRef names = NULL;
    AXError error = AXUIElementCopyActionNames((AXUIElementRef)element, &names);
    [self note:error];
    if (error != kAXErrorSuccess || !names) return @[];
    return [(NSArray *)names autorelease];
}
- (BOOL)setValue:(id)value attribute:(NSString *)attribute of:(id)element {
    AXError error = AXUIElementSetAttributeValue((AXUIElementRef)element, (CFStringRef)attribute, (CFTypeRef)value);
    [self note:error];
    return error == kAXErrorSuccess;
}
- (BOOL)performAction:(NSString *)action of:(id)element {
    AXError error = AXUIElementPerformAction((AXUIElementRef)element, (CFStringRef)action);
    [self note:error];
    return error == kAXErrorSuccess;
}
- (NSTimeInterval)now { return [[NSProcessInfo processInfo] systemUptime]; }
- (void)pause:(NSTimeInterval)seconds { [NSThread sleepForTimeInterval:seconds]; }
@end

id<PortholeReaderAsking> PortholeReaderAX(void) { return [[[PortholeReaderAXAsker alloc] init] autorelease]; }

id PortholeReaderApplication(pid_t pid) {
    AXUIElementRef app = AXUIElementCreateApplication(pid);
    if (!app) return nil;
    AXUIElementSetMessagingTimeout(app, PortholeReaderTimeout);
    return [(id)app autorelease];
}

#pragma mark Reading a Porthole window

static BOOL PortholeReaderIsGroup(id element, id<PortholeReaderAsking> asker) {
    return [[asker attributeNamesOf:element] containsObject:PortholeCheckModeAttribute];
}

NSArray *PortholeReaderGroups(id app, id<PortholeReaderAsking> asker) {
    NSMutableArray *groups = [NSMutableArray array];
    id windows = [asker valueOf:app attribute:NSAccessibilityWindowsAttribute];
    for (id window in [windows isKindOfClass:[NSArray class]] ? windows : @[]) {
        id children = [asker valueOf:window attribute:NSAccessibilityChildrenAttribute];
        for (id child in [children isKindOfClass:[NSArray class]] ? children : @[])
            if (![groups containsObject:child] && PortholeReaderIsGroup(child, asker)) [groups addObject:child];
    }
    if (groups.count) return groups;
    // No window listed (or none of them ours): the focused element, and its parents.
    id at = [asker valueOf:app attribute:NSAccessibilityFocusedUIElementAttribute];
    for (int up = 0; at && up < 64; up++) {
        if (PortholeReaderIsGroup(at, asker)) { [groups addObject:at]; break; }
        at = [asker valueOf:at attribute:NSAccessibilityParentAttribute];
    }
    return groups;
}

NSDictionary *PortholeReaderOutside(id group, id<PortholeReaderAsking> asker, BOOL *cut) {
    NSUInteger timeouts = [asker timeouts];
    NSTimeInterval until = [asker now] + PortholeReaderWalkLimit;
    NSArray *wanted = PortholeAccessibilityNodeAttributes();
    BOOL walkCut = NO;
    NSDictionary *outside = PortholeAccessibilityWalk(group, NSPointerFunctionsObjectPersonality, PortholeAccessibilityNodeLimit,
        ^NSArray *(NSMutableDictionary *node, id element) {
            NSArray *names = [asker attributeNamesOf:element] ?: @[];
            NSMutableArray *asked = [NSMutableArray array];
            for (NSString *attribute in wanted) if ([names containsObject:attribute]) [asked addObject:attribute];
            NSDictionary *answers = [NSDictionary dictionaryWithObjects:[asker valuesOf:element attributes:asked] forKeys:asked];
            id (^value)(NSString *) = ^id(NSString *attribute) {
                id answer = answers[attribute] ?: [asker valueOf:element attribute:attribute];
                return answer == [NSNull null] ? nil : answer;
            };
            BOOL (^settable)(NSString *) = ^BOOL(NSString *attribute) { return [asker isSettable:attribute of:element]; };
            return PortholeAccessibilityFillNode(node, names, value, settable, [asker actionNamesOf:element]);
        },
        ^BOOL { return [asker now] >= until; }, &walkCut);
    if (cut) *cut = walkCut || [asker timeouts] > timeouts;
    return outside;
}

static id PortholeReaderJSON(id string) {
    if (![string isKindOfClass:[NSString class]]) return nil;
    return [NSJSONSerialization JSONObjectWithData:[string dataUsingEncoding:NSUTF8StringEncoding] options:0 error:NULL];
}

static BOOL PortholeReaderPending(id answer) { return !answer || [answer isEqual:@"pending"]; }

NSDictionary *PortholeReaderDump(id app, id<PortholeReaderAsking> asker) {
    NSArray *groups = PortholeReaderGroups(app, asker);
    if (!groups.count) return nil;
    // Ask for every window's Linux snapshot first: the viewer fetches them while the walks go on.
    NSMutableArray *linux = [NSMutableArray array];
    for (id group in groups)
        [linux addObject:[asker valueOf:group attribute:@"PortholeLinuxSnapshot"] ?: (id)[NSNull null]];

    NSMutableArray *windows = [NSMutableArray array];
    for (id group in groups) {
        BOOL cut = NO;
        NSDictionary *outside = PortholeReaderOutside(group, asker, &cut);
        id inside = PortholeReaderJSON([asker valueOf:group attribute:@"PortholeInsideSnapshot"]);
        id window = [asker valueOf:group attribute:NSAccessibilityWindowAttribute];
        id title = window ? [asker valueOf:window attribute:NSAccessibilityTitleAttribute] : nil;
        [windows addObject:[NSMutableDictionary dictionaryWithDictionary:@{
            @"title_present": @((BOOL)([title isKindOfClass:[NSString class]] && [title length] > 0)),
            @"outside": outside ?: (id)[NSNull null],
            @"inside": [inside isKindOfClass:[NSDictionary class]] ? inside : [NSNull null],
            @"linux": [NSNull null],
            @"partial": @((BOOL)(cut || !outside))}]];
    }

    // Then up to 10 s more, however long the walks took: each window is asked again at least once.
    NSTimeInterval until = [asker now] + PortholeReaderLinuxWait;
    for (NSUInteger i = 0; i < groups.count; i++) {
        id answer = linux[i];
        if (answer == [NSNull null]) answer = nil;
        if (PortholeReaderPending(answer)) answer = [asker valueOf:groups[i] attribute:@"PortholeLinuxSnapshot"];
        while (PortholeReaderPending(answer) && [asker now] < until) {
            [asker pause:PortholeReaderLinuxPoll];
            answer = [asker valueOf:groups[i] attribute:@"PortholeLinuxSnapshot"];
        }
        NSDictionary *reply = PortholeReaderPending(answer) ? nil : PortholeReaderJSON(answer);
        if (![reply isKindOfClass:[NSDictionary class]]) {
            windows[i][@"partial"] = @YES;   // the Linux side never came
            continue;
        }
        if ([reply[@"snapshot"] isKindOfClass:[NSDictionary class]]) windows[i][@"linux"] = reply[@"snapshot"];
        if ([reply[@"partial"] isEqual:@YES]) windows[i][@"partial"] = @YES;
    }
    return @{@"windows": windows};
}

static NSUInteger PortholeReaderBelow(NSDictionary *node) {
    NSArray *kids = [node isKindOfClass:[NSDictionary class]] && [node[@"children"] isKindOfClass:[NSArray class]]
                        ? node[@"children"] : @[];
    NSUInteger n = kids.count;
    for (NSDictionary *kid in kids) n += PortholeReaderBelow(kid);
    return n;
}

NSDictionary *PortholeReaderSettle(id app, id<PortholeReaderAsking> asker) {
    NSArray *groups = PortholeReaderGroups(app, asker);
    if (!groups.count) return nil;
    NSUInteger elements = 0;
    BOOL pending = NO;
    for (id group in groups) {
        elements += PortholeReaderBelow(PortholeReaderOutside(group, asker, NULL));
        if (PortholeReaderPending([asker valueOf:group attribute:@"PortholeLinuxSnapshot"])) pending = YES;
    }
    return @{@"windows": @(groups.count), @"elements": @(elements), @"linux": pending ? @"pending" : @"ready"};
}

NSDictionary *PortholeReaderSnapshotOfApp(pid_t pid) {
    id app = PortholeReaderApplication(pid);
    return app ? PortholeReaderDump(app, PortholeReaderAX()) : nil;
}

NSDictionary *PortholeReaderRecord(id app, id<PortholeReaderAsking> asker) {
    NSArray *groups = PortholeReaderGroups(app, asker);
    if (!groups.count) return nil;
    NSMutableArray *windows = [NSMutableArray array];
    for (id group in groups) {
        id records = PortholeReaderJSON([asker valueOf:group attribute:@"PortholeLinuxRecord"]);
        id size = [asker valueOf:group attribute:NSAccessibilitySizeAttribute];
        NSSize s = [size isKindOfClass:[NSValue class]] ? [size sizeValue] : NSZeroSize;
        [windows addObject:@{@"records": [records isKindOfClass:[NSArray class]] ? records : @[],
                             @"window": @{@"size": @[@(s.width), @(s.height)]}}];
    }
    return @{@"windows": windows};
}

NSUInteger PortholeReaderSetMode(id app, id<PortholeReaderAsking> asker, NSString *mode) {
    NSUInteger set = 0;
    for (id group in PortholeReaderGroups(app, asker))
        if ([asker setValue:mode attribute:PortholeCheckModeAttribute of:group]) set++;
    return set;
}

NSDictionary *PortholeReaderLog(id app, id<PortholeReaderAsking> asker) {
    NSArray *groups = PortholeReaderGroups(app, asker);
    if (!groups.count) return nil;
    NSMutableArray *log = [NSMutableArray array];
    NSMutableDictionary *stats = nil;
    long long refused = 0;
    for (id group in groups) {
        id entries = PortholeReaderJSON([asker valueOf:group attribute:@"PortholeQuestionLog"]);
        if ([entries isKindOfClass:[NSArray class]]) [log addObjectsFromArray:entries];
        id counts = PortholeReaderJSON([asker valueOf:group attribute:@"PortholeCheckStats"]);
        if (![counts isKindOfClass:[NSDictionary class]]) continue;
        if (!stats) stats = [[counts mutableCopy] autorelease];
        refused += [counts[@"refused"] longLongValue];
    }
    if (!stats) stats = [NSMutableDictionary dictionary];
    stats[@"refused"] = @(refused);
    return @{@"log": log, @"stats": stats};
}
