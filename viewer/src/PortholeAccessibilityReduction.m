#import "PortholeAccessibilityReduction.h"
#import "PortholeAccessibilityVocabulary.h"

static NSString *const PortholeOther = @"other";
static NSString *const PortholeRefAttribute = @"PortholeRef";

const NSUInteger PortholeAccessibilityNodeLimit = 20000;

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

BOOL PortholeAccessibilityKnows(NSString *list, id name) {
    return [name isKindOfClass:[NSString class]] && [PortholeVocabulary()[list] containsObject:name];
}

// The vocabulary's own word, never the caller's string: AppKit can hand a name over in a buffer it
// reuses for the next request, so a kept name must not be the one it was asked with.
NSString *PortholeAccessibilityWord(id name, NSString *list) {
    NSString *word = [name isKindOfClass:[NSString class]] ? [PortholeVocabulary()[list] member:name] : nil;
    return word ?: PortholeOther;
}

NSString *PortholeAccessibilityServiceRef(id ref) {
    static NSRegularExpression *pattern;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        pattern = [[NSRegularExpression alloc] initWithPattern:@"^:[0-9]+\\.[0-9]+(/[A-Za-z0-9_]+)+$" options:0 error:NULL];
    });
    if (![ref isKindOfClass:[NSString class]]) return nil;
    return [pattern numberOfMatchesInString:ref options:0 range:NSMakeRange(0, [ref length])] == 1 ? ref : nil;
}

NSArray *PortholeAccessibilityHeavyAttributes(void) {
    return @[@"PortholeInsideSnapshot", @"PortholeLinuxSnapshot", @"PortholeQuestionLog", @"PortholeCheckStats",
             @"PortholeLinuxRecord"];
}

NSPoint PortholeAccessibilityTopLeft(NSPoint position, NSSize size) {
    NSArray *screens = [NSScreen screens];
    if (!screens.count) return position;
    return NSMakePoint(position.x, NSMaxY([screens[0] frame]) - (position.y + size.height));
}

NSArray *PortholeAccessibilityNodeAttributes(void) {
    return @[NSAccessibilityRoleAttribute, NSAccessibilitySubroleAttribute, NSAccessibilityTitleAttribute,
             NSAccessibilityDescriptionAttribute, NSAccessibilityEnabledAttribute, NSAccessibilityFocusedAttribute,
             NSAccessibilitySelectedAttribute, NSAccessibilityExpandedAttribute, NSAccessibilityPositionAttribute,
             NSAccessibilitySizeAttribute, NSAccessibilityNumberOfCharactersAttribute, NSAccessibilityChildrenAttribute,
             PortholeRefAttribute];
}

NSArray *PortholeAccessibilityFillNode(NSMutableDictionary *node, NSArray *names, id (^answer)(NSString *attribute),
                                       BOOL (^isSettable)(NSString *attribute), NSArray *actionNames) {
    if (![names isKindOfClass:[NSArray class]]) names = @[];
    id (^value)(NSString *) = ^id(NSString *attribute) {
        return [names containsObject:attribute] ? answer(attribute) : nil;
    };
    BOOL (^settable)(NSString *) = ^BOOL(NSString *attribute) {
        return [names containsObject:attribute] && isSettable(attribute);
    };
    BOOL (^yes)(NSString *) = ^BOOL(NSString *attribute) {
        id v = value(attribute);
        return [v isKindOfClass:[NSNumber class]] && [v boolValue];
    };

    node[@"ref"] = PortholeAccessibilityServiceRef(value(PortholeRefAttribute)) ?: (id)[NSNull null];
    node[@"role"] = PortholeAccessibilityWord(value(NSAccessibilityRoleAttribute), @"ax_roles");
    id subrole = value(NSAccessibilitySubroleAttribute);
    node[@"subrole"] = subrole ? PortholeAccessibilityWord(subrole, @"ax_subroles") : (id)[NSNull null];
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
    for (id action in [actionNames isKindOfClass:[NSArray class]] ? actionNames : @[])
        [actions addObject:PortholeAccessibilityWord(action, @"ax_actions")];
    node[@"actions"] = actions;

    NSMutableArray *attrs = [NSMutableArray array];
    for (id name in names)
        if (PortholeAccessibilityKnows(@"ax_attributes", name) && ![attrs containsObject:name]) [attrs addObject:name];
    node[@"attrs"] = [attrs sortedArrayUsingSelector:@selector(compare:)];

    // From the top left of the screen with the menu bar, as an outside reader sees it.
    id position = value(NSAccessibilityPositionAttribute), size = value(NSAccessibilitySizeAttribute);
    node[@"frame"] = [NSNull null];
    if ([position isKindOfClass:[NSValue class]] && [size isKindOfClass:[NSValue class]]) {
        NSPoint at = [position pointValue];
        NSSize extent = [size sizeValue];
        node[@"frame"] = @[@(at.x), @(at.y), @(extent.width), @(extent.height)];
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
    return [children isKindOfClass:[NSArray class]] ? children : @[];
}

NSMutableDictionary *PortholeAccessibilityWalk(id root, NSPointerFunctionsOptions identity, NSUInteger limit,
                                               NSArray *(^fill)(NSMutableDictionary *node, id element),
                                               BOOL (^stop)(void), BOOL *cut) {
    if (cut) *cut = NO;
    if (!root) return nil;
    NSMutableDictionary *top = [NSMutableDictionary dictionaryWithObject:@"" forKey:@"path"];
    NSHashTable *seen = [NSHashTable hashTableWithOptions:identity];
    NSMutableArray *stack = [NSMutableArray arrayWithObject:@[root, top, [NSMutableArray array]]];
    [seen addObject:root];
    NSUInteger count = 0;
    while (stack.count) {
        NSArray *at = [[stack.lastObject retain] autorelease];
        [stack removeLastObject];
        if (stop && stop()) {
            // Cut short: what is left out is the rest of the tree in order, so no kept node's path changes.
            if (cut) *cut = YES;
            [at[2] removeObjectIdenticalTo:at[1]];
            for (NSArray *rest in stack) [rest[2] removeObjectIdenticalTo:rest[1]];
            break;
        }
        NSMutableDictionary *node = at[1];
        NSMutableArray *children = [NSMutableArray array];
        node[@"children"] = children;
        NSArray *kids = fill(node, at[0]);
        count++;
        NSMutableArray *pending = [NSMutableArray array];
        for (id kid in kids) {
            if ([seen containsObject:kid]) continue;
            if (count + stack.count + pending.count >= limit) { if (cut) *cut = YES; continue; }
            [seen addObject:kid];
            NSString *path = [node[@"path"] length] ? [NSString stringWithFormat:@"%@/%lu", node[@"path"], (unsigned long)children.count]
                                                     : [NSString stringWithFormat:@"%lu", (unsigned long)children.count];
            NSMutableDictionary *shell = [NSMutableDictionary dictionaryWithObject:path forKey:@"path"];
            [children addObject:shell];
            [pending addObject:@[kid, shell, children]];
        }
        // Depth first, in order: the first child is taken next.
        for (NSArray *p in [pending reverseObjectEnumerator]) [stack addObject:p];
    }
    return top[@"children"] ? top : nil;
}
