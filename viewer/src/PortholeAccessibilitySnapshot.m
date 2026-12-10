#import "PortholeAccessibilitySnapshot.h"
#import "PortholeAccessibilityClient.h"
#import "PortholeAccessibilityMirror.h"
#import "PortholeAccessibilityVocabulary.h"
#include <math.h>

// A mode not set again within this long falls back to "off".
static const NSTimeInterval PortholeCheckModeLasts = 600;
// Question log entries kept, the oldest dropped.
static const NSUInteger PortholeQuestionLogLimit = 50000;
// Nodes a snapshot holds at most: past this, what is left is left out.
static const NSUInteger PortholeSnapshotLimit = 20000;

static NSString *const PortholeOther = @"other";

// The vocabulary's lists, as sets: ax_roles, ax_subroles, ax_attributes, ax_actions, ...
static NSDictionary *PortholeVocabulary(void) {
    static NSDictionary *vocabulary;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSData *data = [NSData dataWithBytesNoCopy:(void *)PortholeAccessibilityVocabularyJSON
                                            length:sizeof(PortholeAccessibilityVocabularyJSON) freeWhenDone:NO];
        NSDictionary *lists = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
        NSMutableDictionary *sets = [NSMutableDictionary dictionary];
        for (NSString *key in lists) sets[key] = [NSSet setWithArray:lists[key]];
        vocabulary = [sets copy];
    });
    return vocabulary;
}

// `name` where the list has it, else "other".
static NSString *PortholeWord(id name, NSString *list) {
    return [name isKindOfClass:[NSString class]] && [PortholeVocabulary()[list] containsObject:name] ? name : PortholeOther;
}

// A live service ref (a bus name and an object path, as porthole_a11y_check.REF), else nil: saved
// structure's "p:<window>:<path>" refs, and anything else, are left out.
static NSString *PortholeServiceRef(id ref) {
    static NSRegularExpression *pattern;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        pattern = [[NSRegularExpression alloc] initWithPattern:@"^:[0-9]+\\.[0-9]+(/[A-Za-z0-9_]+)+$" options:0 error:NULL];
    });
    if (![ref isKindOfClass:[NSString class]]) return nil;
    return [pattern numberOfMatchesInString:ref options:0 range:NSMakeRange(0, [ref length])] == 1 ? ref : nil;
}

static NSString *PortholeJSON(id object) {
    NSData *data = object ? [NSJSONSerialization dataWithJSONObject:object options:0 error:NULL] : nil;
    return data ? [[[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] autorelease] : nil;
}

// Snapshots being taken: what they ask is the check's own question, never logged.
static NSUInteger PortholeSnapshotting;

#pragma mark The inside snapshot

static NSString *const PortholeRefAttribute = @"PortholeRef";

// One element's node, its children's shells appended to `children` (and their elements to `kids`).
static NSMutableDictionary *PortholeFillNode(NSMutableDictionary *node, id element, NSMutableArray *kids) {
    NSArray *names = [element respondsToSelector:@selector(accessibilityAttributeNames)]
        ? [element accessibilityAttributeNames] : @[];
    if (![names isKindOfClass:[NSArray class]]) names = @[];
    id (^value)(NSString *) = ^id(NSString *attribute) {
        return [names containsObject:attribute] ? [element accessibilityAttributeValue:attribute] : nil;
    };
    BOOL (^settable)(NSString *) = ^BOOL(NSString *attribute) {
        return [names containsObject:attribute] && [element respondsToSelector:@selector(accessibilityIsAttributeSettable:)] &&
               [element accessibilityIsAttributeSettable:attribute];
    };
    BOOL (^yes)(NSString *) = ^BOOL(NSString *attribute) {
        id v = value(attribute);
        return [v isKindOfClass:[NSNumber class]] && [v boolValue];
    };

    // The window's group stands for the Linux window.
    id ref = [element conformsToProtocol:@protocol(PortholeAccessibilityHost)]
        ? [[(id<PortholeAccessibilityHost>)element a11yMirror] liveRefFor:[(id<PortholeAccessibilityHost>)element a11yWindowRef]]
        : value(PortholeRefAttribute);
    node[@"ref"] = PortholeServiceRef(ref) ?: (id)[NSNull null];
    node[@"role"] = PortholeWord(value(NSAccessibilityRoleAttribute), @"ax_roles");
    id subrole = value(NSAccessibilitySubroleAttribute);
    node[@"subrole"] = subrole ? PortholeWord(subrole, @"ax_subroles") : (id)[NSNull null];
    BOOL named = NO;
    for (NSString *attribute in @[NSAccessibilityTitleAttribute, NSAccessibilityDescriptionAttribute]) {
        id name = value(attribute);
        if ([name isKindOfClass:[NSString class]] && [name length]) named = YES;
    }
    node[@"named"] = @(named);

    NSMutableArray *states = [NSMutableArray array];
    if (yes(NSAccessibilityEnabledAttribute)) [states addObject:@"enabled"];
    if (yes(NSAccessibilityFocusedAttribute)) [states addObject:@"focused"];
    if (yes(NSAccessibilitySelectedAttribute)) [states addObject:@"selected"];
    id expanded = value(NSAccessibilityExpandedAttribute);
    if ([expanded isKindOfClass:[NSNumber class]]) [states addObject:[expanded boolValue] ? @"expanded" : @"collapsed"];
    if (settable(NSAccessibilityFocusedAttribute)) [states addObject:@"focusable"];
    if (settable(NSAccessibilityValueAttribute)) [states addObject:@"editable"];
    node[@"states"] = [states sortedArrayUsingSelector:@selector(compare:)];

    NSMutableArray *actions = [NSMutableArray array];
    if ([element respondsToSelector:@selector(accessibilityActionNames)])
        for (id action in [element accessibilityActionNames] ?: @[]) [actions addObject:PortholeWord(action, @"ax_actions")];
    node[@"actions"] = actions;

    NSMutableArray *attrs = [NSMutableArray array];
    NSSet *known = PortholeVocabulary()[@"ax_attributes"];
    for (id name in names) if ([known containsObject:name] && ![attrs containsObject:name]) [attrs addObject:name];
    node[@"attrs"] = [attrs sortedArrayUsingSelector:@selector(compare:)];

    // On the Mac screen, from the top left of the screen with the menu bar, as an outside reader sees it.
    id position = value(NSAccessibilityPositionAttribute), size = value(NSAccessibilitySizeAttribute);
    node[@"frame"] = [NSNull null];
    if ([position isKindOfClass:[NSValue class]] && [size isKindOfClass:[NSValue class]]) {
        NSPoint at = [position pointValue];
        NSSize extent = [size sizeValue];
        NSArray *screens = [NSScreen screens];
        CGFloat top = screens.count ? NSMaxY([screens[0] frame]) : 0;
        node[@"frame"] = @[@(at.x), @(screens.count ? top - (at.y + extent.height) : at.y), @(extent.width), @(extent.height)];
    }

    // Text: its length, and unless a password's, its selection and lines (the lines from its value,
    // which never leaves here).
    node[@"text"] = [NSNull null];
    id length = value(NSAccessibilityNumberOfCharactersAttribute);
    if ([length isKindOfClass:[NSNumber class]]) {
        BOOL secure = [subrole isEqual:NSAccessibilitySecureTextFieldSubrole];
        id range = secure ? nil : value(NSAccessibilitySelectedTextRangeAttribute);
        id selection = [NSNull null], lines = [NSNull null];
        if ([range isKindOfClass:[NSValue class]] && [range rangeValue].location != NSNotFound)
            selection = @[@([range rangeValue].location), @([range rangeValue].length)];
        id text = secure ? nil : value(NSAccessibilityValueAttribute);
        if ([text isKindOfClass:[NSString class]])
            lines = @([[text componentsSeparatedByString:@"\n"] count]);
        node[@"text"] = @{@"length": @([length integerValue]), @"selection": selection, @"lines": lines};
    }

    id children = value(NSAccessibilityChildrenAttribute);
    if ([children isKindOfClass:[NSArray class]]) [kids addObjectsFromArray:children];
    return node;
}

static NSUInteger PortholeSnapshotsTaken;
NSUInteger PortholeAccessibilityInsideSnapshotsTaken(void) { return PortholeSnapshotsTaken; }

NSDictionary *PortholeAccessibilityInsideSnapshot(id root) {
    if (!root) return nil;
    PortholeSnapshotsTaken++;
    PortholeSnapshotting++;
    NSMutableDictionary *top = [NSMutableDictionary dictionaryWithObject:@"" forKey:@"path"];
    @try {
        NSHashTable *seen = [NSHashTable hashTableWithOptions:NSPointerFunctionsObjectPointerPersonality];
        NSMutableArray *stack = [NSMutableArray arrayWithObject:@[root, top]];
        NSUInteger count = 0;
        while (stack.count) {
            NSArray *at = [[stack.lastObject retain] autorelease];
            [stack removeLastObject];
            id element = at[0];
            NSMutableDictionary *node = at[1];
            [seen addObject:element];
            NSMutableArray *kids = [NSMutableArray array], *children = [NSMutableArray array];
            PortholeFillNode(node, element, kids);
            node[@"children"] = children;
            count++;
            NSMutableArray *pending = [NSMutableArray array];
            for (id kid in kids) {
                if ([seen containsObject:kid] || count + stack.count + pending.count >= PortholeSnapshotLimit) continue;
                [seen addObject:kid];
                NSString *path = [node[@"path"] length] ? [NSString stringWithFormat:@"%@/%lu", node[@"path"], (unsigned long)children.count]
                                                         : [NSString stringWithFormat:@"%lu", (unsigned long)children.count];
                NSMutableDictionary *shell = [NSMutableDictionary dictionaryWithObject:path forKey:@"path"];
                [children addObject:shell];
                [pending addObject:@[kid, shell]];
            }
            // Depth first, in order: the first child is taken next.
            for (NSArray *p in [pending reverseObjectEnumerator]) [stack addObject:p];
        }
    } @finally {
        PortholeSnapshotting--;
    }
    return top;
}

#pragma mark The check

BOOL PortholeAccessibilityIsActingAttribute(NSString *attribute) {
    return [@[NSAccessibilityValueAttribute, NSAccessibilitySelectedTextRangeAttribute, NSAccessibilitySelectedRowsAttribute,
              NSAccessibilityFocusedAttribute] containsObject:attribute ?: @""];
}

@implementation PortholeAccessibilityCheck {
    NSString *_mode;
    NSTimeInterval _setAt;     // when the mode was last set
    NSTimeInterval _since;     // when it last left "off"
    NSUInteger _refused;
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
    [_mode release];
    [_log release];
    [_clock release];
    [super dealloc];
}

- (NSTimeInterval)now { return _clock ? _clock() : [[NSProcessInfo processInfo] systemUptime]; }

- (NSString *)mode {
    if (![_mode isEqualToString:@"off"] && [self now] - _setAt >= PortholeCheckModeLasts) {
        [_mode release];
        _mode = @"off";
    }
    return _mode;
}

- (void)setMode:(id)mode {
    if (![mode isKindOfClass:[NSString class]] || ![@[@"off", @"observe", @"act"] containsObject:mode]) return;
    NSTimeInterval now = [self now];
    if ([self.mode isEqualToString:@"off"] && ![mode isEqualToString:@"off"]) {
        [_log removeAllObjects];
        _head = 0;
        _refused = 0;
        _since = now;
    }
    [_mode release];
    _mode = [mode copy];
    _setAt = now;
}

- (BOOL)refuses {
    if (![self.mode isEqualToString:@"observe"]) return NO;
    _refused++;
    return YES;
}

- (NSUInteger)refused { return _refused; }

- (BOOL)logging { return !PortholeSnapshotting && ![self.mode isEqualToString:@"off"]; }

- (void)log:(NSString *)question ref:(NSString *)ref param:(NSString *)param answer:(NSString *)answer
     length:(id)length empty:(BOOL)empty {
    NSDictionary *entry = @{@"t": @((long long)llround(([self now] - _since) * 1000)),
                            @"ref": PortholeServiceRef(ref) ?: (id)[NSNull null],
                            @"q": question, @"param": param ?: (id)[NSNull null], @"answer": answer,
                            @"length": length ?: (id)[NSNull null], @"empty": @(empty)};
    if (_log.count < PortholeQuestionLogLimit) { [_log addObject:entry]; return; }
    _log[_head] = entry;
    _head = (_head + 1) % PortholeQuestionLogLimit;
}

- (void)noteQuestion:(NSString *)question ref:(NSString *)ref param:(NSString *)param answer:(id)answer {
    if (![self logging]) return;
    NSString *q = PortholeWord(question, @"ax_attributes"), *type;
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
    [self log:PortholeWord(action, @"ax_actions") ref:ref param:nil answer:refused ? @"refused" : @"nil" length:nil empty:YES];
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

NSArray *PortholeAccessibilityCheckAttributes(void) {
    return @[PortholeInsideSnapshotAttribute, PortholeLinuxSnapshotAttribute, PortholeCheckModeAttribute,
             PortholeQuestionLogAttribute, PortholeCheckStatsAttribute];
}

NSArray *PortholeAccessibilityCheckListedAttributes(void) { return @[PortholeCheckModeAttribute]; }

id PortholeAccessibilityCheckAttributeValue(NSView<PortholeAccessibilityHost> *view, NSString *attribute) {
    if ([attribute isEqualToString:PortholeInsideSnapshotAttribute])
        return PortholeJSON(PortholeAccessibilityInsideSnapshot(view));
    if ([attribute isEqualToString:PortholeLinuxSnapshotAttribute])
        return PortholeJSON([[view a11yMirror] linuxSnapshotOf:[view a11yXid]]) ?: @"pending";
    if ([attribute isEqualToString:PortholeCheckModeAttribute]) return [view a11yCheck].mode;
    if ([attribute isEqualToString:PortholeQuestionLogAttribute]) return PortholeJSON([[view a11yCheck] questionLog]);
    if ([attribute isEqualToString:PortholeCheckStatsAttribute]) {
        id client = [view a11yMirror].client;
        NSMutableDictionary *stats = [NSMutableDictionary dictionary];
        // Whole numbers (milliseconds rounded), as a report's counts are.
        NSDictionary *counts = [client respondsToSelector:@selector(statsCounts)] ? [client statsCounts] : nil;
        for (NSString *key in counts) stats[key] = @((long long)llround([counts[key] doubleValue]));
        stats[@"refused"] = @([[view a11yCheck] refused]);
        return PortholeJSON(stats);
    }
    return nil;
}

BOOL PortholeAccessibilityCheckSetValue(NSView<PortholeAccessibilityHost> *view, NSString *attribute, id value) {
    if (![attribute isEqualToString:PortholeCheckModeAttribute]) return NO;
    [[view a11yCheck] setMode:value];
    return YES;
}
