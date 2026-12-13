#import "PortholeAccessibilitySnapshot.h"
#import "PortholeAccessibilityClient.h"
#import "PortholeAccessibilityMirror.h"
#import "PortholeAccessibilityReduction.h"
#include <math.h>

// A mode not set again within this long falls back to "off".
static const NSTimeInterval PortholeCheckModeLasts = 600;
// Question log entries kept, the oldest dropped.
static const NSUInteger PortholeQuestionLogLimit = 50000;

static NSString *PortholeJSON(id object) {
    NSData *data = object ? [NSJSONSerialization dataWithJSONObject:object options:0 error:NULL] : nil;
    return data ? [[[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] autorelease] : nil;
}

// Snapshots being taken: what they ask is the check's own question, never logged.
static NSUInteger PortholeSnapshotting;

#pragma mark The inside snapshot

// One element's node, from what it answers through 10.9's attribute API; its position turned to the
// top left, as an outside reader gets it from the AX API.
static NSArray *PortholeFillInsideNode(NSMutableDictionary *node, id element) {
    NSArray *names = [element respondsToSelector:@selector(accessibilityAttributeNames)]
        ? [element accessibilityAttributeNames] : @[];
    id (^value)(NSString *) = ^id(NSString *attribute) {
        id answer = [element accessibilityAttributeValue:attribute];
        if ([attribute isEqualToString:NSAccessibilityPositionAttribute] && [answer isKindOfClass:[NSValue class]]) {
            id size = [element accessibilityAttributeValue:NSAccessibilitySizeAttribute];
            if (![size isKindOfClass:[NSValue class]]) return nil;
            answer = [NSValue valueWithPoint:PortholeAccessibilityTopLeft([answer pointValue], [size sizeValue])];
        }
        return answer;
    };
    BOOL (^settable)(NSString *) = ^BOOL(NSString *attribute) {
        return [element respondsToSelector:@selector(accessibilityIsAttributeSettable:)] &&
               [element accessibilityIsAttributeSettable:attribute];
    };
    NSArray *actions = [element respondsToSelector:@selector(accessibilityActionNames)] ? [element accessibilityActionNames] : @[];
    return PortholeAccessibilityFillNode(node, names, value, settable, actions);
}

static NSUInteger PortholeSnapshotsTaken;
NSUInteger PortholeAccessibilityInsideSnapshotsTaken(void) { return PortholeSnapshotsTaken; }

NSDictionary *PortholeAccessibilityInsideSnapshot(id root) {
    if (!root) return nil;
    PortholeSnapshotsTaken++;
    PortholeSnapshotting++;
    @try {
        return PortholeAccessibilityWalk(root, NSPointerFunctionsObjectPointerPersonality, PortholeAccessibilityNodeLimit,
                                         ^NSArray *(NSMutableDictionary *node, id element) {
                                             return PortholeFillInsideNode(node, element);
                                         }, nil, NULL);
    } @finally {
        PortholeSnapshotting--;
    }
}

#pragma mark The check

BOOL PortholeAccessibilityIsActingAttribute(NSString *attribute) {
    return [@[NSAccessibilityValueAttribute, NSAccessibilitySelectedTextRangeAttribute, NSAccessibilitySelectedRowsAttribute,
              NSAccessibilityFocusedAttribute] containsObject:attribute ?: @""];
}

@implementation PortholeAccessibilityCheck {
    NSString *_mode;           // one of the three constant words: never retained or released
    NSTimeInterval _setAt;     // when the mode was last set
    NSTimeInterval _since;     // when it last left "off"
    NSUInteger _refused;
    NSUInteger _dropped;       // entries let go once the log was full
    NSMutableArray *_log;      // a ring once full: _head is the oldest
    NSUInteger _head;
}
@synthesize clock = _clock;

- (instancetype)init {
    if ((self = [super init])) {
        _mode = @"off";
        _log = [[NSMutableArray alloc] init];
    }
    return self;
}

- (void)dealloc {
    [_log release];
    [_clock release];
    [super dealloc];
}

- (NSTimeInterval)now { return _clock ? _clock() : [[NSProcessInfo processInfo] systemUptime]; }

- (NSString *)mode {
    if (![_mode isEqualToString:@"off"] && [self now] - _setAt >= PortholeCheckModeLasts) _mode = @"off";
    return _mode;
}

// The mode kept is one of the three constants, never the asker's string: AppKit hands a set value in
// a buffer it reuses, and -copy of an immutable no-copy string is that same string (see c7809f6).
- (void)setMode:(id)mode {
    NSArray *modes = @[@"off", @"observe", @"act"];
    NSUInteger i = [mode isKindOfClass:[NSString class]] ? [modes indexOfObject:mode] : NSNotFound;
    if (i == NSNotFound) return;
    mode = modes[i];
    NSTimeInterval now = [self now];
    if ([self.mode isEqualToString:@"off"] && ![mode isEqualToString:@"off"]) {
        [_log removeAllObjects];
        _head = 0;
        _refused = 0;
        _dropped = 0;
        _since = now;
    }
    _mode = mode;
    _setAt = now;
}

- (BOOL)refuses {
    if (![self.mode isEqualToString:@"observe"]) return NO;
    _refused++;
    return YES;
}

- (NSUInteger)refused { return _refused; }

- (NSUInteger)dropped { return _dropped; }

- (BOOL)logging { return !PortholeSnapshotting && ![self.mode isEqualToString:@"off"]; }

- (void)log:(NSString *)question ref:(NSString *)ref param:(NSString *)param answer:(NSString *)answer
     length:(id)length empty:(BOOL)empty {
    NSDictionary *entry = @{@"t": @((long long)llround(([self now] - _since) * 1000)),
                            @"ref": PortholeAccessibilityServiceRef(ref) ?: (id)[NSNull null],
                            @"q": question, @"param": param ?: (id)[NSNull null], @"answer": answer,
                            @"length": length ?: (id)[NSNull null], @"empty": @(empty)};
    if (_log.count < PortholeQuestionLogLimit) { [_log addObject:entry]; return; }
    _log[_head] = entry;
    _head = (_head + 1) % PortholeQuestionLogLimit;
    _dropped++;
}

- (void)noteQuestion:(NSString *)question ref:(NSString *)ref param:(NSString *)param answer:(id)answer {
    if (![self logging]) return;
    NSString *q = PortholeAccessibilityWord(question, @"ax_attributes"), *type;
    id length = nil;
    if (!answer) type = @"nil";
    else if ([answer isKindOfClass:[NSString class]]) { type = @"string"; length = @([answer length]); }
    else if ([answer isKindOfClass:[NSAttributedString class]]) { type = @"attributed"; length = @([answer length]); }
    else if ([answer isKindOfClass:[NSArray class]]) { type = @"array"; length = @([answer count]); }
    else if ([answer isKindOfClass:[NSDictionary class]]) { type = @"dictionary"; length = @([answer count]); }
    else if ([answer isKindOfClass:[NSNumber class]])
        type = CFGetTypeID((CFTypeRef)answer) == CFBooleanGetTypeID() ? @"bool" : @"number";
    else if ([answer isKindOfClass:[NSValue class]]) {
        const char *kind = [answer objCType];
        if (!strcmp(kind, @encode(NSRange))) { type = @"range"; length = @([answer rangeValue].length); }
        else if (!strcmp(kind, @encode(NSPoint))) type = @"point";
        else if (!strcmp(kind, @encode(NSSize))) type = @"size";
        else if (!strcmp(kind, @encode(NSRect))) type = @"rect";
        else type = @"value";
    } else type = @"element";
    [self log:q ref:ref param:param answer:type length:length empty:!answer || (length && ![length unsignedIntegerValue])];
}

- (void)noteAction:(NSString *)action ref:(NSString *)ref refused:(BOOL)refused {
    if (![self logging]) return;
    [self log:PortholeAccessibilityWord(action, @"ax_actions") ref:ref param:nil answer:refused ? @"refused" : @"nil" length:nil empty:YES];
}

- (NSArray *)questionLog {
    if (_log.count < PortholeQuestionLogLimit || !_head) return [[_log copy] autorelease];
    NSMutableArray *ordered = [NSMutableArray arrayWithCapacity:_log.count];
    [ordered addObjectsFromArray:[_log subarrayWithRange:NSMakeRange(_head, _log.count - _head)]];
    [ordered addObjectsFromArray:[_log subarrayWithRange:NSMakeRange(0, _head)]];
    return ordered;
}
@end

#pragma mark The window's group

static NSString *const PortholeInsideSnapshotAttribute = @"PortholeInsideSnapshot";
static NSString *const PortholeLinuxSnapshotAttribute = @"PortholeLinuxSnapshot";
static NSString *const PortholeCheckModeAttribute = @"PortholeCheckMode";
static NSString *const PortholeQuestionLogAttribute = @"PortholeQuestionLog";
static NSString *const PortholeCheckStatsAttribute = @"PortholeCheckStats";
static NSString *const PortholeGroupRefAttribute = @"PortholeRef";
static NSString *const PortholeLinuxRecordAttribute = @"PortholeLinuxRecord";

NSArray *PortholeAccessibilityCheckListedAttributes(void) { return @[PortholeCheckModeAttribute, PortholeGroupRefAttribute]; }

NSArray *PortholeAccessibilityCheckAttributes(void) {
    return [PortholeAccessibilityHeavyAttributes() arrayByAddingObjectsFromArray:PortholeAccessibilityCheckListedAttributes()];
}

id PortholeAccessibilityCheckAttributeValue(NSView<PortholeAccessibilityHost> *view, NSString *attribute) {
    if ([attribute isEqualToString:PortholeInsideSnapshotAttribute])
        return PortholeJSON(PortholeAccessibilityInsideSnapshot(view));
    if ([attribute isEqualToString:PortholeLinuxSnapshotAttribute])
        return PortholeJSON([[view a11yMirror] linuxSnapshotOf:[view a11yXid]]) ?: @"pending";
    if ([attribute isEqualToString:PortholeLinuxRecordAttribute]) {
        NSString *window = [view a11yWindowRef];
        return PortholeJSON(window ? [[view a11yMirror] heldRecordsOfWindow:window] : @[]) ?: @"[]";
    }
    if ([attribute isEqualToString:PortholeCheckModeAttribute]) return [view a11yCheck].mode;
    // The group stands for the Linux window.
    if ([attribute isEqualToString:PortholeGroupRefAttribute]) return [[view a11yMirror] liveRefFor:[view a11yWindowRef]];
    if ([attribute isEqualToString:PortholeQuestionLogAttribute]) return PortholeJSON([[view a11yCheck] questionLog]);
    if ([attribute isEqualToString:PortholeCheckStatsAttribute]) {
        id client = [view a11yMirror].client;
        NSMutableDictionary *stats = [NSMutableDictionary dictionary];
        // Whole numbers (milliseconds rounded), as a report's counts are.
        NSDictionary *counts = [client respondsToSelector:@selector(statsCounts)] ? [client statsCounts] : nil;
        for (NSString *key in counts) stats[key] = @((long long)llround([counts[key] doubleValue]));
        stats[@"refused"] = @([[view a11yCheck] refused]);
        stats[@"dropped"] = @([[view a11yCheck] dropped]);   // log entries let go: the cost is that much more
        return PortholeJSON(stats);
    }
    return nil;
}

BOOL PortholeAccessibilityCheckSetValue(NSView<PortholeAccessibilityHost> *view, NSString *attribute, id value) {
    if (![attribute isEqualToString:PortholeCheckModeAttribute]) return NO;
    [[view a11yCheck] setMode:value];
    return YES;
}
