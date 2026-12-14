#import "PortholeAccessibilityElement.h"
#import "PortholeAccessibilityClient.h"
#import "PortholeAccessibilityGeometry.h"
#import "PortholeAccessibilityRecord.h"
#import "PortholeAccessibilitySnapshot.h"
#import <objc/runtime.h>

// Mac points per Xvfb pixel. 1 until the retina question says otherwise.
static const CGFloat PortholeAccessibilityScale = 1;
// How often a view asks again which window it is, while the app has none to match it.
static const NSTimeInterval PortholeAttachEvery = 5.0;
// An app registers a window with AT-SPI a moment after X maps it, so a window it doesn't have yet
// is looked for again by itself, soon and then less often, until the next wait would be the 5 s.
static const NSTimeInterval PortholeAttachSoon = 0.25;

static NSTimeInterval PortholeAttachWait(NSUInteger misses) {
    NSTimeInterval wait = PortholeAttachSoon;
    for (NSUInteger i = 1; i < misses && wait < PortholeAttachEvery; i++) wait *= 2;
    return MIN(wait, PortholeAttachEvery);
}

void (*PortholeAccessibilityPostNotification)(id element, NSString *notification) = NULL;

NSString *PortholeAccessibilityNotificationFor(NSString *what) {
    static NSDictionary *table;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        table = [@{@"created": NSAccessibilityCreatedNotification,
                   @"destroyed": NSAccessibilityUIElementDestroyedNotification,
                   @"children": NSAccessibilityLayoutChangedNotification,
                   @"frame": NSAccessibilityLayoutChangedNotification,
                   @"value": NSAccessibilityValueChangedNotification,
                   @"state": NSAccessibilityValueChangedNotification,   // always told, its text or not
                   @"title": NSAccessibilityTitleChangedNotification,
                   @"focus": NSAccessibilityFocusedUIElementChangedNotification,
                   @"selection": NSAccessibilitySelectedTextChangedNotification,
                   // What a reader asked about and missed has come: it asks again on hearing this.
                   @"arrived": NSAccessibilitySelectedTextChangedNotification} retain];
    });
    return what ? table[what] : nil;
}

static NSString *PortholeString(id v) { return [v isKindOfClass:[NSString class]] ? v : nil; }
static NSNumber *PortholeNumber(id v) { return [v isKindOfClass:[NSNumber class]] ? v : nil; }
static NSArray *PortholeArray(id v) { return [v isKindOfClass:[NSArray class]] ? v : nil; }
static NSDictionary *PortholeDictionary(id v) { return [v isKindOfClass:[NSDictionary class]] ? v : nil; }

// Roles a Mac names by AXTitle rather than AXDescription.
static BOOL PortholeIsButtonRole(NSString *role) {
    return [@[NSAccessibilityButtonRole, NSAccessibilityCheckBoxRole, NSAccessibilityRadioButtonRole,
              NSAccessibilityPopUpButtonRole, NSAccessibilityMenuItemRole] containsObject:role ?: @""];
}
// Roles whose rows a reader walks: AXRows, AXVisibleRows, AXSelectedRows (and no columns).
static BOOL PortholeHasRows(NSString *role) {
    return [@[NSAccessibilityTableRole, NSAccessibilityListRole, NSAccessibilityOutlineRole] containsObject:role ?: @""];
}
// What a reader can operate, and so may read dimmed: never a container (table, list, group, row,
// cell, outline) nor text.
static BOOL PortholeIsControlRole(NSString *role) {
    return [@[NSAccessibilityButtonRole, NSAccessibilityCheckBoxRole, NSAccessibilityRadioButtonRole,
              NSAccessibilityTextFieldRole, NSAccessibilityTextAreaRole, NSAccessibilityMenuItemRole,
              NSAccessibilityPopUpButtonRole, NSAccessibilityComboBoxRole, NSAccessibilitySliderRole,
              NSAccessibilityLinkRole] containsObject:role ?: @""];
}
static BOOL PortholeIsEditableRole(NSString *role) {
    return [@[NSAccessibilityTextFieldRole, NSAccessibilityTextAreaRole] containsObject:role ?: @""];
}
// The AT-SPI actions that activate a node: what makes it worth showing, and what the service's
// press() performs (PRESS_ACTIONS in porthole_a11y.py), compared without case. Chromium's check,
// uncheck and select are its checkboxes', options' and tabs' own. Everything else is said of nodes
// that do nothing themselves: Chromium gives every node clickAncestor (a click that lands on
// whatever clickable holds it) and showContextMenu, and scroll actions to anything that scrolls;
// increment and decrement mean something only on a slider, which shows by its role.
static BOOL PortholeIsActivation(id action) {
    static NSSet *activations;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        activations = [[NSSet setWithArray:@[@"press", @"click", @"activate", @"toggle", @"jump", @"open",
                                             @"expand", @"collapse", @"check", @"uncheck", @"select"]] retain];
    });
    return [activations containsObject:[PortholeString(action) lowercaseString] ?: @""];
}
static BOOL PortholeCanPress(NSDictionary *record) {
    for (id action in PortholeArray(record[@"actions"]))
        if (PortholeIsActivation(action)) return YES;
    return NO;
}
static BOOL PortholeHasState(NSDictionary *record, NSString *state) {
    return [PortholeArray(record[@"states"]) containsObject:state];
}
// A text element's record carries its length.
static BOOL PortholeIsText(NSDictionary *record) { return PortholeNumber(record[@"length"]) != nil; }
// The record's root-coordinate extents, or NO.
static BOOL PortholeExtents(id extents, NSRect *rect) {
    NSArray *e = PortholeArray(extents);
    if (e.count != 4) return NO;
    for (id n in e) if (!PortholeNumber(n)) return NO;
    *rect = NSMakeRect([e[0] doubleValue], [e[1] doubleValue], [e[2] doubleValue], [e[3] doubleValue]);
    return YES;
}
// UTF-16 <-> code points; without the text (a password's, or not held), the counts are taken as equal.
static NSRange PortholeMacRange(NSString *text, NSUInteger start, NSUInteger end) {
    if (end < start) end = start;
    return text ? PortholeUTF16RangeFromCodePoints(text, start, end) : NSMakeRange(start, end - start);
}
static NSRange PortholeLinuxRange(NSString *text, NSRange range) {
    return text ? PortholeCodePointRangeFromUTF16(text, range) : range;
}

// Its live ref, for a check: as the PortholeRef attribute, and in the question log.
static NSString *const PortholeRefAttribute = @"PortholeRef";

static void PortholeHandOut(id value);

static void PortholePost(id element, NSString *notification) {
    if (![notification isEqualToString:NSAccessibilityUIElementDestroyedNotification]) PortholeHandOut(element);
    (PortholeAccessibilityPostNotification ?: NSAccessibilityPostNotification)(element, notification);
}

// AppKit questions being answered: what one asks on the way (NSAccessibilityUnignoredChildren asks
// an ignored child's children) is no answer to AppKit; the outermost one's is.
static NSUInteger PortholeAnswering;

// Brackets one AppKit request for the client's stats.
static void PortholeBegin(PortholeAccessibilityMirror *mirror) {
    id client = mirror.client;
    if ([client respondsToSelector:@selector(beginRequest)]) [client beginRequest];
}
static void PortholeEnd(PortholeAccessibilityMirror *mirror) {
    id client = mirror.client;
    if ([client respondsToSelector:@selector(endRequest)]) [client endRequest];
}

@implementation PortholeAccessibilityElement {
    NSString *_ref;
    NSView<PortholeAccessibilityHost> *_view;   // not retained; nil once detached
    NSMutableArray *_held;                      // actions waiting for a saved node's confirm
    // Kept until the copy reports a change at or below it (forget):
    NSString *_role;                            // what it answers as, once its record is held
    NSArray *_kids;                             // its unignored children
    NSDictionary *_kidAt;                       // child ref -> its index in _kids
    NSArray *_rows;                             // a table's, list's or outline's rows
    NSDictionary *_rowAt;                       // row ref -> its index in _rows
    signed char _ignored;                       // -1: not worked out yet
    BOOL _handed;                               // given to AppKit: in an answer, or posted about
}

+ (instancetype)elementForRef:(NSString *)ref view:(NSView<PortholeAccessibilityHost> *)view {
    if (!PortholeString(ref) || !view) return nil;
    NSMapTable *elements = [view a11yElements];
    PortholeAccessibilityElement *element = [elements objectForKey:ref];
    if (!element) {
        element = [[[self alloc] init] autorelease];
        element->_ref = [ref copy];
        element->_view = view;
        element->_ignored = -1;
        [elements setObject:element forKey:ref];
    }
    return element;
}

- (void)dealloc {
    [_ref release];
    [_held release];
    [self forget];
    [super dealloc];
}

- (NSString *)ref { return _ref; }

// AppKit holds what it is handed, until the element says it went (accessibilityNotifiesWhenDestroyed):
// an element in an answer or a notification is marked, and says so when it goes, whatever it is by
// then (a node first answered unheld, as a group, may be held as an ignored wrapper later).
static void PortholeHandOut(id value) {
    if ([value isKindOfClass:[PortholeAccessibilityElement class]])
        ((PortholeAccessibilityElement *)value)->_handed = YES;
    else if ([value isKindOfClass:[NSArray class]])
        for (id item in (NSArray *)value) PortholeHandOut(item);
}

// An outermost answer's value, marked as handed to AppKit.
static id PortholeAnswer(id value) {
    if (!PortholeAnswering) PortholeHandOut(value);
    return value;
}

// Says it went, if AppKit was ever handed it; detached first, so that what AppKit asks as it posts
// (whether it is ignored) is answered as gone. Once: it is out of the view's elements by then.
- (void)goes {
    BOOL handed = _handed;
    [self detach];
    if (handed) PortholePost(self, NSAccessibilityUIElementDestroyedNotification);
}

- (void)detach { _view = nil; [_held removeAllObjects]; [self forget]; }

// What it kept goes: something at or below it changed in the copy.
- (void)forget {
    [_role release]; _role = nil;
    [_kids release]; _kids = nil;
    [_kidAt release]; _kidAt = nil;
    [_rows release]; _rows = nil;
    [_rowAt release]; _rowAt = nil;
    _ignored = -1;
}

// The copy changed at `ref`: what its element, its children's and its ancestors' kept may depend on
// it (a child's role or name decides whether the parent shows it, a list's length its rows).
+ (void)forgetAround:(NSString *)ref inView:(NSView<PortholeAccessibilityHost> *)view {
    PortholeAccessibilityMirror *mirror = [view a11yMirror];
    NSMapTable *elements = [view a11yElements];
    NSString *live = [mirror liveRefFor:ref];
    [[elements objectForKey:ref] forget];
    [[elements objectForKey:live] forget];
    for (NSString *kid in [mirror heldChildrenOf:live]) [[elements objectForKey:kid] forget];
    NSString *up = live;
    for (NSUInteger depth = 0; depth < 256 && (up = [mirror parentOf:up]); depth++) [[elements objectForKey:up] forget];
    NSString *window = view.a11yWindowRef;
    if (window) [[elements objectForKey:window] forget];
}

// --- reading the copy ---

- (PortholeAccessibilityMirror *)mirror { return _view ? [_view a11yMirror] : nil; }
- (PortholeAccessibilityCheck *)check { return _view ? [_view a11yCheck] : nil; }
- (NSString *)liveRef { return [[self mirror] liveRefFor:_ref] ?: _ref; }
- (void)begin { PortholeBegin([self mirror]); }
- (void)end { PortholeEnd([self mirror]); }

- (NSDictionary *)record { return PortholeDictionary([[self mirror] recordFor:_ref]); }
// Its text, unless a password's; nil while not held (and then fetched).
- (NSString *)text { return PortholeString([[self mirror] textOf:_ref]); }

+ (NSArray *)elementsForRefs:(NSArray *)refs view:(NSView<PortholeAccessibilityHost> *)view {
    NSMutableArray *elements = [NSMutableArray arrayWithCapacity:refs.count];
    for (id ref in refs) {
        id element = [self elementForRef:ref view:view];
        if (element) [elements addObject:element];
    }
    return elements;
}

// Where the view's window is in the app's own coordinates: the top left of its window record's
// extents. NO while the copy doesn't say.
+ (BOOL)windowOriginOfView:(NSView<PortholeAccessibilityHost> *)view origin:(NSPoint *)origin {
    NSString *ref = view.a11yWindowRef;
    NSRect extents;
    if (!ref || !PortholeExtents([[view a11yMirror] recordFor:ref][@"extents"], &extents)) return NO;
    *origin = extents.origin;
    return YES;
}

// A root rectangle on the Mac screen, or NO when the window's place in the app is unknown.
- (BOOL)macRect:(NSRect *)mac fromRoot:(NSRect)root {
    NSPoint origin;
    if (!_view || ![[self class] windowOriginOfView:_view origin:&origin]) return NO;
    *mac = PortholeMacRectFromRoot(root, origin, [_view a11yScreenFrame], PortholeAccessibilityScale);
    return YES;
}

// The element's frame on the Mac screen, or NO when it or its window is unknown.
- (BOOL)macFrame:(NSRect *)frame {
    NSRect root;
    return PortholeExtents([self record][@"extents"], &root) && [self macRect:frame fromRoot:root];
}

// --- acting, without waiting ---

// Sends an action about this element. A saved node the app hasn't confirmed yet holds it until
// the confirm (noteChange:), as the app doesn't know it by its saved ref.
- (void)act:(NSDictionary *)body {
    PortholeAccessibilityMirror *mirror = [self mirror];
    if (!mirror) return;
    if ([mirror isProvisional:_ref]) {
        if (!_held) _held = [[NSMutableArray alloc] init];
        [_held addObject:body];
        return;
    }
    NSMutableDictionary *message = [[body mutableCopy] autorelease];
    message[@"ref"] = [mirror liveRefFor:_ref];
    [mirror.client send:message reply:nil];
}

// A saved element confirmed live: it goes by its live ref from now on, and sends what it held.
// Where the live node has an element already (the warm-up came first), that one answers for it:
// this one sends what it held, then goes, so that no two elements answer for one node.
- (void)confirmedAs:(NSString *)live {
    NSMapTable *elements = [_view a11yElements];
    [[self retain] autorelease];
    if ([elements objectForKey:_ref] == self) [elements removeObjectForKey:_ref];
    BOOL other = [elements objectForKey:live] != nil;
    if (!other) [elements setObject:self forKey:live];
    [_ref release];
    _ref = [live copy];
    [self forget];
    NSArray *held = [[_held copy] autorelease];
    [_held removeAllObjects];
    for (NSDictionary *body in held) [self act:body];
    if (!other) return;
    [self goes];
}

// What it can do: by its actions, or by its role while it is saved structure, which has none.
- (BOOL)canPress:(NSDictionary *)record {
    if (PortholeCanPress(record)) return YES;
    NSString *role = PortholeString(record[@"role"]);
    return [[self mirror] isProvisional:_ref] && (PortholeIsButtonRole(role) || [role isEqual:NSAccessibilityLinkRole]);
}

// What a press on it presses, by ref, from what is held, without asking; nil for none.
// - A row or cell: the one pressable it holds within three levels, where it holds exactly one
//   (VoiceOver's cursor rests on the row in its stead), else itself where it can be pressed.
// - Anything else that can be pressed: itself.
// - Text or an image the app says a click on lands on what holds it (Chromium's clickAncestor:
//   the text in a button): its nearest pressable ancestor, where that is a control, below any row,
//   cell, table, list or the window. Chromium says clickAncestor of every node under any clickable
//   container (React's root, a pane with a click listener): a container, a group, or a pressable
//   that is no control never forwards, so not every node under one offers a press, and none
//   presses the container in its stead.
- (NSString *)pressTarget:(NSDictionary *)record {
    PortholeAccessibilityMirror *mirror = [self mirror];
    NSString *role = PortholeString(record[@"role"]);
    if ([@[NSAccessibilityRowRole, NSAccessibilityCellRole] containsObject:role ?: @""]) {
        NSString *only = mirror ? [self onePressableWithin:3] : nil;
        return only ?: [self canPress:record] ? _ref : nil;
    }
    if ([self canPress:record]) return _ref;
    if (!mirror || ![@[NSAccessibilityStaticTextRole, NSAccessibilityImageRole] containsObject:role ?: @""]) return nil;
    BOOL inside = NO;
    for (id action in PortholeArray(record[@"actions"]))
        if ([[PortholeString(action) lowercaseString] isEqualToString:@"clickancestor"]) inside = YES;
    NSString *window = [mirror liveRefFor:_view.a11yWindowRef], *up = _ref;
    for (NSUInteger depth = 0; inside && depth < 16 && (up = [mirror parentOf:up]); depth++) {
        if ([[mirror liveRefFor:up] isEqual:window]) return nil;
        NSDictionary *held = PortholeDictionary([mirror heldRecordFor:up]);
        NSString *heldRole = PortholeString(held[@"role"]);
        if (PortholeHasRows(heldRole) || [@[NSAccessibilityRowRole, NSAccessibilityCellRole] containsObject:heldRole ?: @""])
            return nil;
        if (PortholeCanPress(held)) return PortholeIsControlRole(heldRole) ? up : nil;
    }
    return nil;
}

// The one pressable it holds within `levels` levels, by ref; nil for none, or for more than one
// (which would be a guess), or while some of what it holds there isn't held (which is fetched): a
// second pressable may be among it.
- (NSString *)onePressableWithin:(NSUInteger)levels {
    PortholeAccessibilityMirror *mirror = [self mirror];
    NSString *found = nil;
    NSMutableArray *level = [NSMutableArray arrayWithObject:_ref];
    for (NSUInteger depth = 0; depth < levels && level.count; depth++) {
        NSMutableArray *next = [NSMutableArray array];
        for (NSString *ref in level) {
            NSArray *kids = PortholeArray([mirror heldChildrenOf:ref]);
            if (!kids) { (void)[mirror childrenOf:ref]; return nil; }
            for (NSString *kid in kids) {
                NSDictionary *held = PortholeDictionary([mirror heldRecordFor:kid]);
                if (!held) { (void)[mirror recordFor:kid]; return nil; }
                if (!PortholeCanPress(held)) { [next addObject:kid]; continue; }
                if (found) return nil;
                found = kid;
            }
        }
        level = next;
    }
    return found;
}

// --- 10.10's getters, which Recaulk's stand-in answers 10.9's attributes from ---

// What it answers as, kept once its record is held (a node only listed is an untitled group).
- (NSString *)role { return [self roleFrom:_role ? nil : [self record]]; }
// ...from what is held only, fetching nothing.
- (NSString *)heldRole { return [self roleFrom:_role ? nil : PortholeDictionary([[self mirror] heldRecordFor:_ref])]; }
- (NSString *)roleFrom:(NSDictionary *)record {
    if (!_view) return NSAccessibilityUnknownRole;
    if (_role) return [[_role retain] autorelease];   // what it kept may go before the reader is done
    NSString *role = PortholeString(record[@"role"]) ?: NSAccessibilityGroupRole;
    // Never a web area, even from an older image or a saved structure: 10.9's VoiceOver takes one
    // for WebKit's and asks it what only WebKit answers.
    if ([role isEqualToString:@"AXWebArea"]) role = NSAccessibilityGroupRole;
    // A row that is its table's only child and holds rows is a row group (Chromium's rowgroup):
    // a group, not a row.
    if ([role isEqualToString:NSAccessibilityRowRole] && [self isRowGroup]) role = NSAccessibilityGroupRole;
    // An outline (an AT-SPI tree) only with rows: GTK's tree views give their cells as its own
    // children, which a reader walks as a group's, and would find none in an outline.
    if ([role isEqualToString:NSAccessibilityOutlineRole] && !self.gatheredRows.count) role = NSAccessibilityGroupRole;
    if (record) _role = [role copy];
    return role;
}

// Its table's, list's or outline's only child, holding rows (as far as the copy holds them).
- (BOOL)isRowGroup {
    PortholeAccessibilityMirror *mirror = [self mirror];
    NSString *parent = [mirror parentOf:_ref];
    if (!PortholeHasRows(PortholeString(PortholeDictionary([mirror heldRecordFor:parent])[@"role"])) ||
        [mirror heldChildrenOf:parent].count != 1) return NO;
    NSUInteger rows = 0;
    for (NSString *kid in [mirror heldChildrenOf:_ref]) {
        NSString *role = PortholeString(PortholeDictionary([mirror heldRecordFor:kid])[@"role"]);
        if (role && ![role isEqualToString:NSAccessibilityRowRole]) return NO;
        if (role) rows++;
    }
    return rows > 0;
}

// The rows below it, in order: its children that are rows, and those of the ignored wrappers
// among them, through up to three (a row group's included). Kept with their places, as its children.
- (NSArray *)gatheredRows {
    if (!_view) return @[];
    if (_rows) return [[_rows retain] autorelease];
    PortholeAccessibilityMirror *mirror = [self mirror];
    NSMutableArray *rows = [NSMutableArray array];
    __block void (^gather)(NSString *, NSUInteger) = nil;
    void (^walk)(NSString *, NSUInteger) = ^(NSString *ref, NSUInteger depth) {
        for (NSString *kid in PortholeArray([mirror childrenOf:ref]) ?: @[]) {
            PortholeAccessibilityElement *element = [[self class] elementForRef:kid view:_view];
            if ([[element heldRole] isEqualToString:NSAccessibilityRowRole]) [rows addObject:element];
            else if (depth < 3 && [element isIgnored]) gather(kid, depth + 1);
        }
    };
    gather = walk;
    walk(_ref, 0);
    NSMutableDictionary *at = [NSMutableDictionary dictionaryWithCapacity:rows.count];
    [rows enumerateObjectsUsingBlock:^(PortholeAccessibilityElement *row, NSUInteger i, BOOL *stop) {
        (void)stop;
        if (!at[row.ref]) at[row.ref] = @(i);
    }];
    _rows = [rows copy];
    _rowAt = [at copy];
    return [[_rows retain] autorelease];
}

- (NSString *)accessibilityRole {
    [self begin];
    NSString *role = [self role];
    [self end];
    return role;
}

- (NSString *)accessibilitySubrole {
    [self begin];
    NSString *subrole = PortholeString([self record][@"subrole"]);
    [self end];
    return subrole;
}

// AppKit's words for the role, as its own elements say them. A role AppKit has no words for comes
// back as itself ("AXSomethingNew"), which a reader would speak: that is said as a group. A landmark
// is said as WebKit on 10.9 says it: AppKit has no words for those.
- (NSString *)accessibilityRoleDescription {
    static NSDictionary *landmarks;
    if (!landmarks)
        landmarks = [@{@"AXLandmarkMain": @"main", @"AXLandmarkNavigation": @"navigation",
                       @"AXLandmarkBanner": @"banner", @"AXLandmarkComplementary": @"complementary",
                       @"AXLandmarkContentInfo": @"content information", @"AXLandmarkSearch": @"search",
                       @"AXLandmarkApplication": @"application"} retain];
    [self begin];
    NSString *role = [self role], *subrole = [self accessibilitySubrole];
    NSString *description = subrole ? landmarks[subrole] : nil;
    if (!description) description = NSAccessibilityRoleDescription(role, subrole);
    if (!description.length || [description isEqualToString:role])
        description = NSAccessibilityRoleDescription(NSAccessibilityGroupRole, nil);
    [self end];
    return description;
}

// An unnamed button's or focus stop's name from what it holds: a tool tip child's, else that of
// its one labelled child (of two or more, which would be a guess). nil for none. From what is held
// only: asking for a name fetches nothing, and a child's record arriving later is told as the
// holder's title changing (noteChange).
- (NSString *)nameFromChildren {
    PortholeAccessibilityMirror *mirror = [self mirror];
    NSString *only = nil;
    NSUInteger labelled = 0;
    for (id ref in PortholeArray([mirror heldChildrenOf:_ref]) ?: @[]) {
        NSDictionary *child = PortholeDictionary([mirror heldRecordFor:ref]);
        NSString *label = PortholeString(child[@"label"]);
        if (!label.length) continue;
        if ([child[@"atspi_role"] isEqual:@"tool tip"]) return label;
        labelled++;
        only = label;
    }
    return labelled == 1 ? only : nil;
}

// Whether it would take its name from what it holds: a button or focus stop the app left unnamed.
- (BOOL)namesFromChildren:(NSDictionary *)record {
    return record && !PortholeString(record[@"label"]).length && !PortholeString(record[@"description"]).length &&
           (PortholeIsButtonRole(PortholeString(record[@"role"])) || PortholeHasState(record, @"focusable"));
}

// Its name: the label, or where the app left that empty (Zoom's fields), the description. A
// button or focus stop with neither takes one from what it holds (nameFromChildren).
- (NSString *)nameIfButton:(BOOL)button {
    [self begin];
    NSDictionary *record = [self record];
    NSString *name = nil;
    if (record && PortholeIsButtonRole(PortholeString(record[@"role"])) == button) {
        name = PortholeString(record[@"label"]);
        if (!name.length) name = PortholeString(record[@"description"]);
        if (!name.length && (button || PortholeHasState(record, @"focusable"))) name = [self nameFromChildren];
        if (!name.length) name = nil;
    }
    [self end];
    return name;
}
- (NSString *)accessibilityTitle { return [self nameIfButton:YES]; }
- (NSString *)accessibilityLabel { return [self nameIfButton:NO]; }

- (id)accessibilityValue {
    [self begin];
    NSDictionary *record = [self record];
    id value = PortholeIsSecure(record) ? nil : record[@"value"];
    [self end];
    return PortholeString(value) ?: PortholeNumber(value);
}

// Every way in that acts on the app (10.9's attribute API, and 10.10's methods, which AppKit calls
// directly from 10.10 on) asks this first: a check that only looks has it refused, and counted.
- (BOOL)refuses { return [[self check] refuses]; }

- (void)setAccessibilityValue:(id)value { if (![self refuses]) [self putValue:value]; }
- (void)setAccessibilityFocused:(BOOL)focused { if (![self refuses]) [self putFocused:focused]; }
- (void)setAccessibilitySelectedTextRange:(NSRange)range { if (![self refuses]) [self putSelectedTextRange:range]; }
- (BOOL)accessibilityPerformPress { return ![self refuses] && [self press]; }
// Rows aren't selected from the Mac; a check that only looks is still refused it.
- (void)setAccessibilitySelectedRows:(NSArray *)rows { (void)rows; (void)[self refuses]; }

// The app's answer comes back as events: a refused set leaves the app's value showing. The text is
// copied character by character (-mutableCopy always does; -copy of an immutable no-copy string is
// itself), since AppKit may reuse the buffer behind it before the message is written.
- (void)putValue:(id)value {
    if (!PortholeString(value)) return;
    [self begin];
    if (PortholeIsEditableRole(PortholeString([self record][@"role"])))
        [self act:@{@"op": @"set_value", @"text": [[value mutableCopy] autorelease]}];
    [self end];
}

// Whether it is the view's window: the root, which the view answers for.
- (BOOL)isWindowRoot {
    PortholeAccessibilityMirror *mirror = [self mirror];
    NSString *window = _view.a11yWindowRef;
    return window && [[mirror liveRefFor:_ref] isEqual:[mirror liveRefFor:window]];
}

// Whether a held ancestor, up to eight levels up, is editable: it is inside an editable region.
// Any editable ancestor will do, unlike `region`'s unbroken run: an island that isn't editable
// inside a region (a mention, the placeholder) is inside it too, and passed over, its text being
// the region's. Eight levels reach a composer's text; `region` climbs sixteen, as a part that
// takes focus may sit deeper in an editor than text that doesn't.
- (BOOL)isInsideEditable {
    PortholeAccessibilityMirror *mirror = [self mirror];
    NSString *up = _ref;
    for (NSUInteger depth = 0; depth < 8 && (up = [mirror parentOf:up]); depth++)
        if (PortholeHasState(PortholeDictionary([mirror heldRecordFor:up]), @"editable")) return YES;
    return NO;
}

// The editable region it is a part of: its topmost ancestor up an unbroken run of editable ones,
// where it is editable itself, and only where the region's text is put together from its parts
// (its record says "flat"), so holds the part's; nil otherwise. Focus on a part, and what a part
// posts, is then the region's. Elsewhere (Qt's editable combo box, which has no text) the part is
// the field.
- (PortholeAccessibilityElement *)region {
    PortholeAccessibilityMirror *mirror = [self mirror];
    if (!PortholeHasState(PortholeDictionary([mirror heldRecordFor:_ref]), @"editable")) return nil;
    NSString *at = _ref, *root = nil, *up;
    for (NSUInteger depth = 0; depth < 16 && (up = [mirror parentOf:at]); depth++) {
        if (!PortholeHasState(PortholeDictionary([mirror heldRecordFor:up]), @"editable")) break;
        root = at = up;
    }
    NSDictionary *held = root ? PortholeDictionary([mirror heldRecordFor:root]) : nil;
    if (![PortholeNumber(held[@"flat"]) boolValue] || !PortholeIsText(held)) return nil;
    return [[self class] elementForRef:root view:_view];
}

// A group with nothing to say: no name, description or label, no focus, no activation, no text, and
// not a row, table, list or outline (by its AT-SPI role either), nor the window's root; or anything
// inside an editable region that doesn't take focus. A reader is shown its children in its place. A
// node not held yet isn't: nothing says what it is. porthole_a11y_check.py's _carries_something mirrors
// this, so a check doesn't count what's folded here as lost: change the two together.
- (BOOL)isPointless {
    PortholeAccessibilityMirror *mirror = [self mirror];
    NSDictionary *record = PortholeDictionary([mirror heldRecordFor:_ref]);   // not a reader's question
    if (!record || [self isWindowRoot]) return NO;
    // Inside an editable region (Blink and Gecko make every node in one editable): its text is the
    // region's, the text area a reader is on; text there that isn't editable is the region's
    // placeholder. What takes focus (a Qt combo box's line edit) is shown for what it is.
    if (!PortholeHasState(record, @"focusable") && !PortholeHasState(record, @"focused") && [self isInsideEditable])
        return YES;
    if (![[self roleFrom:record] isEqualToString:NSAccessibilityGroupRole]) return NO;
    if ([PortholeString(record[@"subrole"]) hasPrefix:@"AXLandmark"]) return NO;   // VoiceOver's Landmarks rotor
    if (PortholeString(record[@"label"]).length || PortholeString(record[@"description"]).length) return NO;
    if (PortholeHasState(record, @"focusable") || PortholeCanPress(record) || PortholeIsText(record)) return NO;
    NSString *atspi = PortholeString(record[@"atspi_role"]) ?: @"";
    if ([atspi isEqualToString:@"table row"]) return [self isRowGroup];   // a row group is a group
    return ![@[@"table", @"list", @"list box", @"list item", @"tree", @"tree table", @"tree item", @"table cell"]
              containsObject:atspi];
}

- (BOOL)isIgnored {
    if (!_view) return NO;
    if (_ignored < 0) _ignored = [self isPointless] ? 1 : 0;
    return _ignored == 1;
}

- (BOOL)accessibilityIsIgnored {
    [self begin];
    BOOL ignored = [self isIgnored];
    [self end];
    return ignored;
}

// Its nearest ancestor that isn't ignored, or the view for the window's root.
- (id)accessibilityParent {
    if (!_view) return nil;
    PortholeAccessibilityMirror *mirror = [self mirror];
    NSString *ref = _ref;
    for (NSUInteger depth = 0; depth < 256; depth++) {
        NSString *parent = [mirror parentOf:ref];
        PortholeAccessibilityElement *element = parent ? [[self class] elementForRef:parent view:_view] : nil;
        if (!element || [element isWindowRoot]) return _view;
        if (![element isIgnored]) return NSAccessibilityUnignoredAncestor(element);
        ref = parent;
    }
    return _view;
}

// Its children, with those ignored answered by theirs; kept, with their places, until the copy
// reports a change at or below it. Not held yet: none (and fetched), and not kept.
- (NSArray *)children {
    if (!_view) return @[];
    if (_kids) return [[_kids retain] autorelease];   // what it kept may go before the reader is done
    NSArray *refs = PortholeArray([[self mirror] childrenOf:_ref]);
    if (!refs) return @[];
    NSArray *kids = NSAccessibilityUnignoredChildren([[self class] elementsForRefs:refs view:_view]) ?: @[];
    NSMutableDictionary *at = [NSMutableDictionary dictionaryWithCapacity:kids.count];
    [kids enumerateObjectsUsingBlock:^(PortholeAccessibilityElement *kid, NSUInteger i, BOOL *stop) {
        (void)stop;
        if ([kid isKindOfClass:[PortholeAccessibilityElement class]] && !at[kid.ref]) at[kid.ref] = @(i);
    }];
    _kids = [kids copy];
    _kidAt = [at copy];
    return [[_kids retain] autorelease];
}

- (NSArray *)accessibilityChildren {
    [self begin];
    NSArray *children = [self children];
    [self end];
    return children;
}

- (NSUInteger)accessibilityIndexOfChild:(id)child {
    if (![child isKindOfClass:[PortholeAccessibilityElement class]]) return NSNotFound;
    [self begin];
    NSArray *kids = [self children];
    NSNumber *at = _kidAt[[(PortholeAccessibilityElement *)child ref]];
    NSUInteger index = at && at.unsignedIntegerValue < kids.count && kids[at.unsignedIntegerValue] == child
        ? at.unsignedIntegerValue : NSNotFound;
    [self end];
    return index;
}

- (id)accessibilityWindow { return [_view window]; }
- (id)accessibilityTopLevelUIElement { return [_view window]; }

- (NSRect)accessibilityFrame {
    [self begin];
    NSRect frame;
    if (![self macFrame:&frame]) frame = NSZeroRect;
    [self end];
    return frame;
}

// --- tables and lists ---

// Its rows (gatheredRows) where it is a table, list or outline; else nil.
- (NSArray *)rows {
    if (!_view || !PortholeHasRows([self role])) return nil;
    return [self gatheredRows];
}

// A row's place among its rows, or NSNotFound.
- (NSUInteger)indexOfRow:(PortholeAccessibilityElement *)row {
    NSArray *rows = [self rows];
    NSNumber *at = _rowAt[row.ref];
    return at && at.unsignedIntegerValue < rows.count && rows[at.unsignedIntegerValue] == row ? at.unsignedIntegerValue : NSNotFound;
}

// The rows showing: those the app says are showing and, where both frames are known, inside its own.
- (NSArray *)visibleRows {
    NSArray *rows = [self rows];
    if (!rows) return nil;
    NSRect mine, theirs;
    BOOL framed = PortholeExtents([self record][@"extents"], &mine);
    NSMutableArray *visible = [NSMutableArray array];
    for (PortholeAccessibilityElement *row in rows) {
        NSDictionary *record = [row record];
        if (PortholeArray(record[@"states"]) && !PortholeHasState(record, @"showing")) continue;
        if (framed && PortholeExtents(record[@"extents"], &theirs) && !NSIntersectsRect(mine, theirs)) continue;
        [visible addObject:row];
    }
    return visible;
}

// A menu's items the app highlights (selected, or focused: Chromium focuses the item it highlights),
// which VoiceOver asks a menu for. From what is held.
- (NSArray *)highlightedItems {
    NSMutableArray *items = [NSMutableArray array];
    for (NSString *kid in PortholeArray([[self mirror] heldChildrenOf:_ref]) ?: @[]) {
        NSDictionary *held = PortholeDictionary([[self mirror] heldRecordFor:kid]);
        if (!PortholeHasState(held, @"selected") && !PortholeHasState(held, @"focused")) continue;
        id item = [[self class] elementForRef:kid view:_view];
        if (item) [items addObject:item];
    }
    return items;
}

- (NSArray *)selectedRows {
    NSArray *rows = [self rows];
    if (!rows) return nil;
    NSMutableArray *selected = [NSMutableArray array];
    for (PortholeAccessibilityElement *row in rows) if ([row rowIsSelected]) [selected addObject:row];
    return selected;
}

// A row selected: it says so, or what it holds within three levels does (Chromium says a grid
// row's aria-selected on whatever carries it: the row, its cell, or the button in the cell), as
// selected or checked. From what is held.
- (BOOL)rowIsSelected {
    PortholeAccessibilityMirror *mirror = [self mirror];
    NSMutableArray *level = [NSMutableArray arrayWithObject:_ref];
    for (NSUInteger depth = 0; depth <= 3 && level.count; depth++) {
        NSMutableArray *next = [NSMutableArray array];
        for (NSString *ref in level) {
            NSDictionary *held = PortholeDictionary([mirror heldRecordFor:ref]);
            if (PortholeHasState(held, @"selected") || PortholeHasState(held, @"checked")) return YES;
            [next addObjectsFromArray:PortholeArray([mirror heldChildrenOf:ref]) ?: @[]];
        }
        level = next;
    }
    return NO;
}

// The table, list or outline a row is one of (through the ignored wrappers its rows were gathered
// through), or nil.
- (PortholeAccessibilityElement *)rowsHolder {
    PortholeAccessibilityMirror *mirror = [self mirror];
    NSString *ref = _ref;
    for (NSUInteger depth = 0; depth < 4 && (ref = [mirror parentOf:ref]); depth++) {
        PortholeAccessibilityElement *up = [[self class] elementForRef:ref view:_view];
        if (PortholeHasRows([up role])) return up;
        if (![up isIgnored]) return nil;
    }
    return nil;
}

// A row's place among its table's rows, or nil: its table is its parent, or above it through the
// ignored wrappers the rows were gathered through.
- (NSNumber *)rowIndex {
    if (!_view || ![[self role] isEqualToString:NSAccessibilityRowRole]) return nil;
    PortholeAccessibilityMirror *mirror = [self mirror];
    NSString *ref = _ref;
    for (NSUInteger depth = 0; depth < 4 && (ref = [mirror parentOf:ref]); depth++) {
        PortholeAccessibilityElement *up = [[self class] elementForRef:ref view:_view];
        if (PortholeHasRows([up role])) {
            NSUInteger index = [up indexOfRow:self];
            return index == NSNotFound ? nil : @(index);
        }
        if (![up isIgnored]) return nil;
    }
    return nil;
}

- (BOOL)hasState:(NSString *)state or:(NSString *)other {
    [self begin];
    NSDictionary *record = [self record];
    BOOL has = PortholeHasState(record, state) || (other && PortholeHasState(record, other));
    [self end];
    return has;
}
- (BOOL)hasState:(NSString *)state { return [self hasState:state or:nil]; }
// Dimmed only when the app says so, and only a control: one whose record has states but neither
// enabled nor sensitive. Containers never are (Chromium gives a read-only grid neither); nor is
// one without states (saved structure, or not held yet). One gone is.
- (BOOL)isAccessibilityEnabled {
    if (!_view) return NO;
    [self begin];
    NSDictionary *record = [self record];
    BOOL enabled = !PortholeIsControlRole([self role]) || !PortholeArray(record[@"states"]) ||
                   PortholeHasState(record, @"enabled") || PortholeHasState(record, @"sensitive");
    [self end];
    return enabled;
}
- (BOOL)isAccessibilityFocused { return [self hasState:@"focused"]; }
- (BOOL)isAccessibilitySelected {
    if (!_view) return NO;
    [self begin];
    BOOL selected = [[self role] isEqualToString:NSAccessibilityRowRole] ? [self rowIsSelected]
                                                                         : PortholeHasState([self record], @"selected");
    [self end];
    return selected;
}

- (void)putFocused:(BOOL)focused {
    if (!focused) return;   // the Mac can't unfocus an element without focusing another
    [self begin];
    [self act:@{@"op": @"focus_element"}];
    [self end];
}

// --- text ---

- (NSInteger)accessibilityNumberOfCharacters {
    [self begin];
    NSDictionary *record = [self record];
    NSString *text = PortholeIsText(record) ? [self text] : nil;
    NSInteger count = text ? (NSInteger)text.length : [PortholeNumber(record[@"length"]) integerValue];
    [self end];
    return count;
}

- (NSRange)selectedRangeIn:(NSDictionary *)record text:(NSString *)text {
    NSArray *selection = PortholeArray(record[@"selection"]);
    if (selection.count == 2 && PortholeNumber(selection[0]) && PortholeNumber(selection[1]) &&
        [selection[0] integerValue] >= 0 && [selection[1] integerValue] >= 0)
        return PortholeMacRange(text, [selection[0] unsignedIntegerValue], [selection[1] unsignedIntegerValue]);
    NSNumber *caret = PortholeNumber(record[@"caret"]);
    if (caret && caret.integerValue >= 0)
        return PortholeMacRange(text, caret.unsignedIntegerValue, caret.unsignedIntegerValue);
    return NSMakeRange(NSNotFound, 0);
}

- (NSRange)accessibilitySelectedTextRange {
    [self begin];
    NSDictionary *record = [self record];
    NSRange range = PortholeIsText(record) ? [self selectedRangeIn:record text:[self text]] : NSMakeRange(NSNotFound, 0);
    [self end];
    return range;
}

- (void)putSelectedTextRange:(NSRange)range {
    [self begin];
    if (PortholeIsText([self record]) && range.location != NSNotFound) {
        NSRange linux = PortholeLinuxRange([self text], range);
        [self act:@{@"op": @"set_selection", @"start": @(linux.location), @"end": @(linux.location + linux.length)}];
    }
    [self end];
}

- (NSString *)accessibilitySelectedText {
    [self begin];
    NSDictionary *record = [self record];
    NSString *text = PortholeIsText(record) ? [self text] : nil, *selected = nil;
    NSRange range = [self selectedRangeIn:record text:text];
    if (text && range.location != NSNotFound && NSMaxRange(range) <= text.length)
        selected = [text substringWithRange:range];
    [self end];
    return selected;
}

// Lines are what the app's text says they are (newlines), as the service's own line op counts them.
static NSInteger PortholeLineOf(NSString *text, NSUInteger index) {
    if (index > text.length) index = text.length;
    NSInteger line = 0;
    for (NSUInteger i = 0; i < index; i++) if ([text characterAtIndex:i] == '\n') line++;
    return line;
}

- (NSInteger)accessibilityInsertionPointLineNumber {
    [self begin];
    NSDictionary *record = [self record];
    NSString *text = PortholeIsText(record) ? [self text] : nil;
    NSRange range = [self selectedRangeIn:record text:text];
    NSInteger line = text && range.location != NSNotFound ? PortholeLineOf(text, range.location) : 0;
    [self end];
    return line;
}

- (NSRange)accessibilityVisibleCharacterRange {
    return NSMakeRange(0, (NSUInteger)[self accessibilityNumberOfCharacters]);
}

- (NSInteger)accessibilityLineForIndex:(NSInteger)index {
    [self begin];
    NSString *text = [self text];
    NSInteger line = text && index >= 0 ? PortholeLineOf(text, (NSUInteger)index) : 0;
    [self end];
    return line;
}

- (NSRange)accessibilityRangeForLine:(NSInteger)line {
    [self begin];
    NSString *text = [self text];
    NSRange range = NSMakeRange(NSNotFound, 0);
    if (text && line >= 0) {
        NSUInteger start = 0;
        for (NSInteger at = 0; at < line && start <= text.length; at++) {
            NSRange newline = [text rangeOfString:@"\n" options:0 range:NSMakeRange(start, text.length - start)];
            start = newline.location == NSNotFound ? text.length + 1 : NSMaxRange(newline);
        }
        if (start <= text.length) {
            NSRange newline = [text rangeOfString:@"\n" options:0 range:NSMakeRange(start, text.length - start)];
            range = NSMakeRange(start, (newline.location == NSNotFound ? text.length : NSMaxRange(newline)) - start);
        }
    }
    [self end];
    return range;
}

// Text not held yet answers empty (and is fetched); a password's never answers.
- (NSString *)accessibilityStringForRange:(NSRange)range {
    [self begin];
    NSDictionary *record = [self record];
    NSString *text = PortholeIsText(record) ? [self text] : nil, *string = nil;
    if (text && range.location != NSNotFound && range.location <= text.length)
        string = [text substringWithRange:NSMakeRange(range.location, MIN(range.length, text.length - range.location))];
    else if (!text && PortholeIsText(record) && !PortholeIsSecure(record))
        string = @"";
    [self end];
    return string;
}

// The range's bounds on the Mac screen, or NO when unknown (and then fetched).
- (BOOL)macBounds:(NSRect *)frame forRange:(NSRange)range {
    if (range.location == NSNotFound || !_view) return NO;
    [self begin];
    NSRect root, field;
    NSString *text = [self text];
    NSRange linux = PortholeLinuxRange(text, range);
    BOOL known = [[self mirror] boxOfText:_ref from:linux.location to:linux.location + linux.length box:&root];
    // A line break is a box of its own, as NSTextView gives it: from the end of its line's text
    // (where the service puts it, no wider than nothing) to the line's right edge, the field's.
    if (known && range.length == 1 && NSMaxRange(range) <= text.length && [text characterAtIndex:range.location] == '\n' &&
        PortholeExtents([self record][@"extents"], &field) && NSMaxX(field) > NSMinX(root))
        root.size.width = NSMaxX(field) - NSMinX(root);
    known = known && [self macRect:frame fromRoot:root];
    [self end];
    return known;
}

- (NSRect)accessibilityFrameForRange:(NSRange)range {
    NSRect frame;
    return [self macBounds:&frame forRange:range] ? frame : NSZeroRect;
}

- (NSRange)accessibilityRangeForPosition:(NSPoint)point {
    NSRange range = NSMakeRange(NSNotFound, 0);
    NSPoint origin;
    if (!_view || ![[self class] windowOriginOfView:_view origin:&origin]) return range;
    [self begin];
    NSPoint root = PortholeRootPointFromMac(point, origin, [_view a11yScreenFrame], PortholeAccessibilityScale);
    NSUInteger offset = [[self mirror] offsetInText:_ref atRootPoint:root];
    if (offset != NSNotFound) {
        NSString *text = [self text];
        NSUInteger at = PortholeMacRange(text, offset, offset).location;
        range = text && at < text.length ? [text rangeOfComposedCharacterSequenceAtIndex:at] : NSMakeRange(at, 0);
    }
    [self end];
    return range;
}

- (BOOL)press {
    [self begin];
    NSString *target = _view ? [self pressTarget:[self record]] : nil;
    if (target) {
        PortholeAccessibilityElement *pressed = [target isEqual:_ref] ? self : [[self class] elementForRef:target view:_view];
        [pressed act:@{@"op": @"press"}];
    }
    [self end];
    return target != nil;
}

// --- 10.9's attribute API, where the stand-in's mapping doesn't say what this element means ---

// 10.9's AppKit drops what an element that isn't a view posts (value, selected text, title,
// layout; focus and created excepted) unless the element answers YES to this private question.
- (BOOL)accessibilitySupportsNotifications { return YES; }
// 10.9's contract for an element that posts (NSAccessibility.h): one object per node for as long as
// the node lasts, which posts AXUIElementDestroyed when it goes. Saying so also makes AppKit name
// the element to a reader by identity. Otherwise it names it by its path of child indexes from the
// window, asking each ancestor its parent and its index of the child on every question (the walk
// that cost a VoiceOver move 3 s in Signal), and finds it again by that path when an action comes,
// which lands a press on whatever holds the place once the app's lists have changed.
- (BOOL)accessibilityNotifiesWhenDestroyed { return YES; }

static NSArray *PortholeCommonAttributes(void) {
    return @[NSAccessibilityRoleAttribute, NSAccessibilitySubroleAttribute,
        NSAccessibilityRoleDescriptionAttribute, NSAccessibilityTitleAttribute, NSAccessibilityDescriptionAttribute,
        NSAccessibilityValueAttribute, NSAccessibilityEnabledAttribute, NSAccessibilityFocusedAttribute,
        NSAccessibilitySelectedAttribute, NSAccessibilityParentAttribute, NSAccessibilityChildrenAttribute,
        NSAccessibilityWindowAttribute, NSAccessibilityTopLevelUIElementAttribute, NSAccessibilityPositionAttribute,
        NSAccessibilitySizeAttribute, PortholeRefAttribute];
}
static NSArray *PortholeRowsAttributes(void) {
    return @[NSAccessibilityRowsAttribute, NSAccessibilityVisibleRowsAttribute, NSAccessibilityColumnsAttribute,
             NSAccessibilitySelectedRowsAttribute];
}
// 10.9's own attributes of a list, which VoiceOver walks a list by: its rows that show, and are selected.
static NSArray *PortholeListAttributes(void) {
    return @[NSAccessibilityVisibleChildrenAttribute, NSAccessibilitySelectedChildrenAttribute];
}
static NSArray *PortholeTextAttributes(void) {
    return @[NSAccessibilityNumberOfCharactersAttribute, NSAccessibilitySelectedTextAttribute,
        NSAccessibilitySelectedTextRangeAttribute, NSAccessibilityInsertionPointLineNumberAttribute,
        NSAccessibilityVisibleCharacterRangeAttribute];
}
// A text field's or area's too: the hint it shows while empty (Signal's "Message <name>"), never
// part of its value.
static NSArray *PortholeEditableAttributes(void) {
    return [PortholeTextAttributes() arrayByAddingObject:NSAccessibilityPlaceholderValueAttribute];
}
// Every attribute any element answers. Anything else a reader asks (VoiceOver asks many, and
// floods an element it thinks is busy) is nil at once, without looking at the copy.
static NSSet *PortholeAnsweredAttributes(void) {
    static NSSet *answered;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableArray *all = [NSMutableArray arrayWithArray:PortholeCommonAttributes()];
        [all addObjectsFromArray:PortholeEditableAttributes()];
        [all addObjectsFromArray:PortholeRowsAttributes()];
        [all addObjectsFromArray:PortholeListAttributes()];
        [all addObject:NSAccessibilityIndexAttribute];
        answered = [[NSSet setWithArray:all] retain];
    });
    return answered;
}

// One constant list per role (and a group's with text: a paragraph, heading or terminal): AppKit
// asks for it before nearly every attribute it reads.
static NSArray *PortholeAttributesOfRole(NSString *role, BOOL withText) {
    static NSArray *common, *text, *editable, *rows, *list, *row, *menu;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        common = [PortholeCommonAttributes() retain];
        text = [[common arrayByAddingObjectsFromArray:PortholeTextAttributes()] retain];
        editable = [[common arrayByAddingObjectsFromArray:PortholeEditableAttributes()] retain];
        rows = [[common arrayByAddingObjectsFromArray:PortholeRowsAttributes()] retain];
        list = [[rows arrayByAddingObjectsFromArray:PortholeListAttributes()] retain];
        row = [[common arrayByAddingObject:NSAccessibilityIndexAttribute] retain];
        menu = [[common arrayByAddingObject:NSAccessibilitySelectedChildrenAttribute] retain];
    });
    if ([role isEqualToString:NSAccessibilityListRole]) return list;
    if ([role isEqualToString:NSAccessibilityMenuRole]) return menu;
    if (PortholeHasRows(role)) return rows;
    if ([role isEqualToString:NSAccessibilityRowRole]) return row;
    if (PortholeIsEditableRole(role)) return editable;
    if ([role isEqualToString:NSAccessibilityStaticTextRole] || (withText && [role isEqualToString:NSAccessibilityGroupRole]))
        return text;
    return common;
}

- (NSArray *)accessibilityAttributeNames {
    [self begin];
    NSArray *names = PortholeAttributesOfRole([self role], PortholeIsText(PortholeDictionary([[self mirror] heldRecordFor:_ref])));
    [self end];
    return names;
}

// What it is asked from outside (not on the way to another answer) goes in the question log, but
// never a check's own question of its ref.
- (id)accessibilityAttributeValue:(NSString *)attribute {
    BOOL outermost = !PortholeAnswering;
    id value = [self answerAttribute:attribute];
    if (outermost && ![attribute isEqual:PortholeRefAttribute])
        [[self check] noteQuestion:attribute ref:[self liveRef] param:nil answer:value];
    return value;
}

- (id)answerAttribute:(NSString *)attribute {
    if (![PortholeAnsweredAttributes() containsObject:attribute ?: @""]) return nil;
    if ([attribute isEqualToString:PortholeRefAttribute]) return _view ? [self liveRef] : nil;
    PortholeAnswering++;
    [self begin];
    id value;
    NSRect frame;
    BOOL position = [attribute isEqualToString:NSAccessibilityPositionAttribute];
    if (position || [attribute isEqualToString:NSAccessibilitySizeAttribute])   // none, rather than a guess
        value = ![self macFrame:&frame] ? nil
            : position ? [NSValue valueWithPoint:frame.origin] : [NSValue valueWithSize:frame.size];
    else if ([attribute isEqualToString:NSAccessibilityRowsAttribute]) value = [self rows];
    else if ([attribute isEqualToString:NSAccessibilityVisibleRowsAttribute]) value = [self visibleRows];
    else if ([attribute isEqualToString:NSAccessibilitySelectedRowsAttribute]) value = [self selectedRows];
    else if ([attribute isEqualToString:NSAccessibilityVisibleChildrenAttribute])
        value = [[self role] isEqualToString:NSAccessibilityListRole] ? [self visibleRows] : nil;
    else if ([attribute isEqualToString:NSAccessibilitySelectedChildrenAttribute])
        value = [[self role] isEqualToString:NSAccessibilityListRole] ? [self selectedRows]
              : [[self role] isEqualToString:NSAccessibilityMenuRole] ? [self highlightedItems] : nil;
    else if ([attribute isEqualToString:NSAccessibilityColumnsAttribute]) value = [self rows] ? @[] : nil;
    else if ([attribute isEqualToString:NSAccessibilityIndexAttribute]) value = [self rowIndex];
    else if ([attribute isEqualToString:NSAccessibilityPlaceholderValueAttribute])
        value = PortholeIsEditableRole([self role]) ? PortholeString([self record][@"placeholder"]) : nil;
    else value = [super accessibilityAttributeValue:attribute];
    [self end];
    PortholeAnswering--;
    return PortholeAnswer(value);
}

- (id)accessibilityHitTest:(NSPoint)point {
    PortholeAnswering++;
    id hit = [super accessibilityHitTest:point];
    PortholeAnswering--;
    return PortholeAnswer(hit);
}

- (id)accessibilityFocusedUIElement {
    PortholeAnswering++;
    id focused = [super accessibilityFocusedUIElement];
    PortholeAnswering--;
    return PortholeAnswer(focused);
}

- (BOOL)accessibilityIsAttributeSettable:(NSString *)attribute {
    [self begin];
    NSDictionary *record = [self record];
    BOOL settable = NO;
    if ([attribute isEqualToString:NSAccessibilityValueAttribute])
        settable = PortholeIsEditableRole(PortholeString(record[@"role"]));
    else if ([attribute isEqualToString:NSAccessibilityFocusedAttribute])
        settable = PortholeHasState(record, @"focusable");
    else if ([attribute isEqualToString:NSAccessibilitySelectedTextRangeAttribute])
        settable = PortholeIsText(record);
    [self end];
    return settable;
}

- (void)accessibilitySetValue:(id)value forAttribute:(NSString *)attribute {
    if (PortholeAccessibilityIsActingAttribute(attribute) && [self refuses]) return;
    [self begin];
    if ([attribute isEqualToString:NSAccessibilityValueAttribute])
        [self putValue:value];
    else if ([attribute isEqualToString:NSAccessibilityFocusedAttribute])
        [self putFocused:[PortholeNumber(value) boolValue]];
    else if ([attribute isEqualToString:NSAccessibilitySelectedTextRangeAttribute] && [value isKindOfClass:[NSValue class]])
        [self putSelectedTextRange:[(NSValue *)value rangeValue]];
    [self end];
}

// The one style a text's characters are read in, as NSTextView gives each of its own: a font. The
// app's isn't known; the system's stands for it.
static NSDictionary *PortholeTextStyle(void) {
    static NSDictionary *attributes;
    if (!attributes) {
        NSFont *font = [NSFont systemFontOfSize:[NSFont systemFontSize]];
        attributes = [@{NSAccessibilityFontTextAttribute: @{
            NSAccessibilityFontFamilyKey: font.familyName ?: @"", NSAccessibilityFontNameKey: font.fontName ?: @"",
            NSAccessibilityVisibleNameKey: font.displayName ?: @"", NSAccessibilityFontSizeKey: @(font.pointSize)}} retain];
    }
    return attributes;
}

// A text's: VoiceOver reads the character at the caret by its range (AXRangeForIndex), a line
// break included, as an attributed string where one is offered (NSTextView and WebKit offer it),
// and asks where the text's one style runs.
static NSArray *PortholeParameterizedAttributes(void) {
    return @[NSAccessibilityStringForRangeParameterizedAttribute, NSAccessibilityAttributedStringForRangeParameterizedAttribute,
             NSAccessibilityBoundsForRangeParameterizedAttribute,
             NSAccessibilityRangeForPositionParameterizedAttribute, NSAccessibilityLineForIndexParameterizedAttribute,
             NSAccessibilityRangeForLineParameterizedAttribute, NSAccessibilityRangeForIndexParameterizedAttribute,
             NSAccessibilityStyleRangeForIndexParameterizedAttribute];
}

- (NSArray *)accessibilityParameterizedAttributeNames {
    [self begin];
    BOOL text = PortholeIsText([self record]);
    [self end];
    return text ? PortholeParameterizedAttributes() : @[];
}

// The kind of a parameterized question's parameter, for the question log.
static NSString *PortholeParameterKind(id parameter) {
    if ([parameter isKindOfClass:[NSNumber class]]) return @"index";
    if (![parameter isKindOfClass:[NSValue class]]) return nil;
    const char *kind = [(NSValue *)parameter objCType];
    if (!strcmp(kind, @encode(NSRange))) return @"range";
    if (!strcmp(kind, @encode(NSPoint))) return @"point";
    return nil;
}

- (id)accessibilityAttributeValue:(NSString *)attribute forParameter:(id)parameter {
    BOOL outermost = !PortholeAnswering;
    id value = [self answerAttribute:attribute forParameter:parameter];
    if (outermost)
        [[self check] noteQuestion:attribute ref:[self liveRef] param:PortholeParameterKind(parameter) answer:value];
    return value;
}

- (id)answerAttribute:(NSString *)attribute forParameter:(id)parameter {
    // Anything else a reader asks is nil at once, as for unparameterized attributes.
    if (![PortholeParameterizedAttributes() containsObject:attribute ?: @""]) return nil;
    NSNumber *number = PortholeNumber(parameter);
    NSValue *boxed = [parameter isKindOfClass:[NSValue class]] ? parameter : nil;
    id value = nil;
    [self begin];
    if ([attribute isEqualToString:NSAccessibilityStringForRangeParameterizedAttribute] && boxed)
        value = [self accessibilityStringForRange:boxed.rangeValue];
    else if ([attribute isEqualToString:NSAccessibilityAttributedStringForRangeParameterizedAttribute] && boxed) {
        // As NSTextView answers: its one style, a font, on every character; none for no characters.
        NSString *plain = [self accessibilityStringForRange:boxed.rangeValue];
        value = plain.length ? [[[NSAttributedString alloc] initWithString:plain attributes:PortholeTextStyle()] autorelease]
                             : nil;
    }
    else if ([attribute isEqualToString:NSAccessibilityBoundsForRangeParameterizedAttribute] && boxed) {
        NSRect bounds;
        if ([self macBounds:&bounds forRange:boxed.rangeValue]) value = [NSValue valueWithRect:bounds];
    }
    else if ([attribute isEqualToString:NSAccessibilityRangeForPositionParameterizedAttribute] && boxed) {
        NSRange range = [self accessibilityRangeForPosition:boxed.pointValue];
        value = range.location == NSNotFound ? nil : [NSValue valueWithRange:range];
    } else if ([attribute isEqualToString:NSAccessibilityLineForIndexParameterizedAttribute] && number)
        value = @([self accessibilityLineForIndex:number.integerValue]);
    else if (([attribute isEqualToString:NSAccessibilityRangeForIndexParameterizedAttribute] ||
              [attribute isEqualToString:NSAccessibilityStyleRangeForIndexParameterizedAttribute]) && number) {
        NSString *text = PortholeIsText([self record]) ? [self text] : nil;
        NSInteger index = number.integerValue;
        if (text && index >= 0 && (NSUInteger)index < text.length)
            value = [NSValue valueWithRange:[attribute isEqualToString:NSAccessibilityStyleRangeForIndexParameterizedAttribute]
                ? NSMakeRange(0, text.length) : [text rangeOfComposedCharacterSequenceAtIndex:(NSUInteger)index]];
    } else if ([attribute isEqualToString:NSAccessibilityRangeForLineParameterizedAttribute] && number) {
        NSRange range = [self accessibilityRangeForLine:number.integerValue];
        value = range.location == NSNotFound ? nil : [NSValue valueWithRange:range];
    }
    [self end];
    return value;
}

- (NSArray *)accessibilityActionNames {
    [self begin];
    NSDictionary *record = [self record];
    BOOL press = _view && [self pressTarget:record];
    [self end];
    return press ? @[NSAccessibilityPressAction] : @[];
}

- (NSString *)accessibilityActionDescription:(NSString *)action { return NSAccessibilityActionDescription(action); }

// A check that only looks presses nothing.
- (void)accessibilityPerformAction:(NSString *)action {
    PortholeAccessibilityCheck *check = [self check];
    BOOL refused = [check refuses];
    if (!refused && [action isEqualToString:NSAccessibilityPressAction]) [self press];
    [check noteAction:action ref:[self liveRef] refused:refused];
}

// --- the view's own questions ---

+ (void)attachView:(NSView<PortholeAccessibilityHost> *)view {
    PortholeAccessibilityMirror *mirror = [view a11yMirror];
    long xid = [view a11yXid];
    if (!mirror || !xid || view.a11yWindowRef || view.a11yAttaching) return;
    NSTimeInterval now = mirror.clock ? mirror.clock() : [[NSProcessInfo processInfo] systemUptime];
    if (view.a11yAttachedAt && now - view.a11yAttachedAt < PortholeAttachWait(view.a11yAttachMisses)) return;
    view.a11yAttachedAt = now;
    view.a11yAttaching = YES;
    BOOL popup = [view a11yPopup];
    id<PortholeAccessibilitySending> client = mirror.client;
    // A popup says so, so the app looks for its menu or list; its saved structure isn't kept.
    NSDictionary *body = popup ? @{@"op": @"window", @"xid": @(xid), @"popup": @YES} : @{@"op": @"window", @"xid": @(xid)};
    [client send:body reply:^(NSDictionary *reply) {
        if ([view a11yMirror] != mirror || !view.a11yAttaching) return;   // the view moved on meanwhile
        view.a11yAttaching = NO;
        NSString *ref = PortholeString(reply[@"ref"]);
        if (!ref) {   // no such window (yet): asked again when next needed, and soon by itself
            NSTimeInterval wait = PortholeAttachWait(++view.a11yAttachMisses);
            if (wait < PortholeAttachEvery)
                [self performSelector:@selector(attachView:) withObject:view afterDelay:wait];
            return;
        }
        view.a11yAttachMisses = 0;
        view.a11yWindowRef = ref;
        // Saved structure is asked first (the service then remembers the warm-up as the window's),
        // and the warm-up right behind it, not from its reply. The service answers one request at
        // a time, so the warm-up waits out provisional's look at the window, at most 250 ms
        // (FINGERPRINT_DEADLINE in porthole_a11y.py); then live nodes replace saved ones.
        if (!popup) [client send:@{@"op": @"provisional", @"xid": @(xid)} reply:^(NSDictionary *saved) {
            if ([view a11yMirror] != mirror || ![view.a11yWindowRef isEqual:ref]) return;
            NSArray *records = PortholeArray(saved[@"records"]);
            if (records.count) [mirror loadProvisional:records forWindow:ref];
        }];
        [mirror warmWindow:ref];
    }];
}

+ (void)forgetView:(NSView<PortholeAccessibilityHost> *)view {
    // Named by identity, each AppKit was handed says it goes; detached first, so that what AppKit
    // asks as it posts (whether it is ignored) is answered as gone, without the copy (whose mirror
    // may be gone already, from the view's dealloc) and without making elements while these are
    // gone through.
    NSMapTable *elements = [view a11yElements];
    NSArray *going = [[elements objectEnumerator] allObjects];
    [elements removeAllObjects];
    NSMutableArray *told = [NSMutableArray arrayWithCapacity:going.count];   // those AppKit was handed
    for (PortholeAccessibilityElement *element in going) {
        if (element->_handed) [told addObject:element];
        [element detach];
    }
    for (PortholeAccessibilityElement *element in told)
        PortholePost(element, NSAccessibilityUIElementDestroyedNotification);
    view.a11yWindowRef = nil;
    PortholeSetFocusTold(view, nil);
    PortholeForgetToldText(view, nil);
    objc_setAssociatedObject(view, &PortholeOpenMenuKey, nil, OBJC_ASSOCIATION_COPY_NONATOMIC);   // gone with it
    view.a11yAttaching = NO;
    view.a11yAttachedAt = 0;
    view.a11yAttachMisses = 0;
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(attachView:) object:view];
}

// The window's root: never handed to a reader (the view answers for it), it keeps the view's children.
+ (PortholeAccessibilityElement *)rootOfView:(NSView<PortholeAccessibilityHost> *)view {
    NSString *window = view.a11yWindowRef;
    if (!window) [self attachView:view];
    return window ? [self elementForRef:window view:view] : nil;
}

+ (NSArray *)childrenOfView:(NSView<PortholeAccessibilityHost> *)view {
    PortholeAccessibilityMirror *mirror = [view a11yMirror];
    if (!mirror) return @[];
    PortholeAnswering++;
    PortholeBegin(mirror);
    NSArray *children = [[self rootOfView:view] children] ?: @[];
    PortholeEnd(mirror);
    PortholeAnswering--;
    return PortholeAnswer(children);
}

+ (NSUInteger)indexOfChild:(id)child inView:(NSView<PortholeAccessibilityHost> *)view {
    PortholeAccessibilityMirror *mirror = [view a11yMirror];
    if (!mirror) return NSNotFound;
    PortholeBegin(mirror);
    PortholeAccessibilityElement *root = [self rootOfView:view];
    NSUInteger index = root ? [root accessibilityIndexOfChild:child] : NSNotFound;
    PortholeEnd(mirror);
    return index;
}

// What a reader is shown for an element: itself, or where it is ignored its nearest ancestor that
// isn't (nil for the view).
+ (id)shown:(PortholeAccessibilityElement *)element inView:(NSView<PortholeAccessibilityHost> *)view {
    if (![element isIgnored]) return element;
    id shown = NSAccessibilityUnignoredAncestor(element);
    return shown == view ? nil : shown;
}

+ (id)hitTest:(NSPoint)point inView:(NSView<PortholeAccessibilityHost> *)view {
    PortholeAccessibilityMirror *mirror = [view a11yMirror];
    if (!mirror) return nil;
    PortholeAnswering++;
    PortholeBegin(mirror);
    id element = nil;
    NSString *window = view.a11yWindowRef;
    NSPoint origin;
    if (!window) [self attachView:view];
    else if ([self windowOriginOfView:view origin:&origin]) {   // else no hit, rather than a guess
        NSPoint root = PortholeRootPointFromMac(point, origin, [view a11yScreenFrame], PortholeAccessibilityScale);
        // The topmost that says something: an ignored wrapper (Electron's empty panel over its
        // page) is passed over for what is under it, not answered by its ancestor; a part of an
        // editable region is the region.
        NSArray *refs = [mirror hitRefs:root inWindow:window] ?: @[];
        for (NSString *ref in refs) {
            PortholeAccessibilityElement *at = [self elementForRef:ref view:view];
            PortholeAccessibilityElement *region = [at isIgnored] ? [at region] : nil;
            if (![at isIgnored]) element = at;
            else if (region && ![region isIgnored]) element = region;
            if (element) break;
        }
        // What is held there says nothing (where nothing is held, the app has nothing either):
        // the app's own answer, once it comes.
        NSString *ref = element || !refs.count ? nil : [mirror appHitAt:root xid:[view a11yXid] inWindow:window];
        if (ref && ![[mirror liveRefFor:ref] isEqual:[mirror liveRefFor:window]])
            element = [self shown:[self elementForRef:ref view:view] inView:view];
    }
    PortholeEnd(mirror);
    PortholeAnswering--;
    return PortholeAnswer(element);
}

+ (id)focusedElementInView:(NSView<PortholeAccessibilityHost> *)view {
    PortholeAccessibilityMirror *mirror = [view a11yMirror];
    if (!mirror) return nil;
    PortholeAnswering++;
    PortholeBegin(mirror);
    NSString *ref = mirror.focusedRef, *window = view.a11yWindowRef;
    id focused = nil;
    if (!ref || !window) focused = nil;
    else if ([ref isEqual:window]) focused = view;
    else if ([[mirror windowOf:ref] isEqual:window] || [[view a11yElements] objectForKey:ref]) {
        PortholeAccessibilityElement *element = [self elementForRef:ref view:view];
        focused = [self shown:[element region] ?: element inView:view];
    }
    PortholeEnd(mirror);
    PortholeAnswering--;
    return PortholeAnswer(focused);
}

// The ref of what focus was last told on in the view (the view's window's for the view), while it
// still has it: focus said again on it is not told again.
static char PortholeFocusToldKey;
static NSString *PortholeFocusTold(NSView *view) { return objc_getAssociatedObject(view, &PortholeFocusToldKey); }
// The value and the selected range last told on each element in the view, by ref, as held when
// told (a keystroke comes as the edited part's event and its region's own, both told on the
// region): one already told is not told again. A focus change or a destroy forgets them.
static char PortholeToldTextKey;
static NSMutableDictionary *PortholeToldText(NSView *view) {
    NSMutableDictionary *told = objc_getAssociatedObject(view, &PortholeToldTextKey);
    if (!told) {
        told = [NSMutableDictionary dictionary];
        objc_setAssociatedObject(view, &PortholeToldTextKey, told, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return told;
}
// What `what` ("value" or "selection") is in a text's `record`: its text and length (the length
// alone where the text isn't held, or is a password's), or its selection and caret. Nil for
// anything else, which is always told ("arrived": a reader asks again on hearing it; "state").
static id PortholeToldOf(NSDictionary *record, NSString *what) {
    if (!PortholeIsText(record)) return nil;   // a control's value may be its states
    NSArray *keys = [what isEqualToString:@"value"] ? @[@"value", @"length"]
                  : [what isEqualToString:@"selection"] ? @[@"selection", @"caret"] : nil;
    if (!keys) return nil;
    return @[record[keys[0]] ?: [NSNull null], record[keys[1]] ?: [NSNull null]];
}
// Whether `what` on `ref` is news: not what was last told for it. If it is, it is now what was told.
static BOOL PortholeTellsText(NSView *view, NSString *ref, NSString *what, NSDictionary *record) {
    id now = PortholeToldOf(record, what);
    if (!ref || !now) return YES;
    NSString *key = [NSString stringWithFormat:@"%@ %@", what, ref];
    NSMutableDictionary *told = PortholeToldText(view);
    if ([told[key] isEqual:now]) return NO;
    told[key] = now;
    return YES;
}
// Forgets what was told on `ref` (nil: on every element).
static void PortholeForgetToldText(NSView *view, NSString *ref) {
    NSMutableDictionary *told = PortholeToldText(view);
    if (!ref) { [told removeAllObjects]; return; }
    [told removeObjectForKey:[@"value " stringByAppendingString:ref]];
    [told removeObjectForKey:[@"selection " stringByAppendingString:ref]];
}

static void PortholeSetFocusTold(NSView *view, NSString *ref) {
    if (![ref ?: @"" isEqualToString:PortholeFocusTold(view) ?: @""])
        PortholeForgetToldText(view, nil);   // focus moved: what is told next is news
    objc_setAssociatedObject(view, &PortholeFocusToldKey, ref, OBJC_ASSOCIATION_COPY_NONATOMIC);
}

// The menu last told opened (its ref), until it is told closed. HIServices' kAXMenuOpenedNotification
// and kAXMenuClosedNotification, which 10.9's AppKit has no names for: AppKit's menus post the two
// as a pair, and VoiceOver reads a menu between them.
static char PortholeOpenMenuKey;
static void PortholeCloseMenu(NSView<PortholeAccessibilityHost> *view) {
    NSString *open = objc_getAssociatedObject(view, &PortholeOpenMenuKey);
    if (!open) return;
    id menu = [[[view a11yElements] objectForKey:open] retain];
    objc_setAssociatedObject(view, &PortholeOpenMenuKey, nil, OBJC_ASSOCIATION_COPY_NONATOMIC);
    PortholePost(menu ?: view, @"AXMenuClosed");
    [menu release];
}
// Focus on a menu opens it (once); focus on anything but it or its items closes the one open.
static void PortholeTellMenu(NSView<PortholeAccessibilityHost> *view, id shown, NSString *shownRef) {
    NSString *open = objc_getAssociatedObject(view, &PortholeOpenMenuKey);
    if (open && ![open isEqualToString:shownRef ?: @""] &&
        ![open isEqualToString:[[view a11yMirror] parentOf:shownRef] ?: @""])
        PortholeCloseMenu(view);
    if (shown == view || ![[(PortholeAccessibilityElement *)shown role] isEqualToString:NSAccessibilityMenuRole]) return;
    if ([objc_getAssociatedObject(view, &PortholeOpenMenuKey) isEqualToString:shownRef]) return;
    objc_setAssociatedObject(view, &PortholeOpenMenuKey, shownRef, OBJC_ASSOCIATION_COPY_NONATOMIC);
    PortholePost(shown, @"AXMenuOpened");
}

// Posts focus on `shown` unless it was the last told it, and has had it since. Focus told reads
// its value and caret: they are what was told on it.
static void PortholePostFocus(NSView *view, id shown, NSString *shownRef, NSDictionary *record) {
    if ([PortholeFocusTold(view) isEqualToString:shownRef]) return;
    PortholeSetFocusTold(view, shownRef);
    PortholeTellsText(view, shownRef, @"value", record);
    PortholeTellsText(view, shownRef, @"selection", record);
    PortholePost(shown, NSAccessibilityFocusedUIElementChangedNotification);
    PortholeTellMenu((NSView<PortholeAccessibilityHost> *)view, shown, shownRef);   // so VoiceOver says the menu, not nothing
}

static BOOL PortholeIsFocusedRegion(PortholeAccessibilityMirror *mirror, NSString *ref);

+ (BOOL)noteChange:(NSString *)what of:(NSString *)ref inView:(NSView<PortholeAccessibilityHost> *)view
             claim:(BOOL)claim {
    PortholeAccessibilityMirror *mirror = [view a11yMirror];
    if (!mirror || !ref) return NO;
    NSMapTable *elements = [view a11yElements];
    PortholeAccessibilityElement *element = [[[elements objectForKey:ref] retain] autorelease];
    BOOL focus = [what isEqualToString:@"focus"];
    if ([what isEqualToString:@"blur"]) {   // it lost focus, and nothing told took it: its return is news
        NSString *told = PortholeFocusTold(view);
        BOOL had = told && ([told isEqualToString:ref] || [told isEqualToString:[[element region] ref] ?: @""]);
        if (had) PortholeSetFocusTold(view, nil);
        return had;
    }
    if (![@[@"frame", @"selection", @"arrived"] containsObject:what])
        [self forgetAround:ref inView:view];
    if ([what isEqualToString:@"confirmed"]) {
        [element confirmedAs:[mirror liveRefFor:ref]];
        [self forgetAround:[mirror liveRefFor:ref] inView:view];
        return element != nil;
    }
    NSString *window = view.a11yWindowRef;
    if ([what isEqualToString:@"selected"]) {   // a row's selection, if it is in one
        NSString *up = ref;
        for (NSUInteger depth = 0; depth <= 3 && up && ![up isEqual:window]; depth++, up = [mirror parentOf:up]) {
            if (![[mirror windowOf:up] isEqual:window]) break;
            PortholeAccessibilityElement *row = [self elementForRef:up view:view];
            if (![[row heldRole] isEqualToString:NSAccessibilityRowRole]) continue;
            PortholeAccessibilityElement *table = [row rowsHolder];
            if (table) PortholePost([self shown:table inView:view] ?: view, NSAccessibilitySelectedRowsChangedNotification);
            return table != nil;
        }
        return NO;
    }
    if (window && [ref isEqual:window]) {
        if ([what isEqualToString:@"destroyed"]) {   // the app closed it: its contents went with it
            [self forgetView:view];
            what = @"children";
        }
        NSString *notification = PortholeAccessibilityNotificationFor(what);
        if (focus) PortholePostFocus(view, view, window, nil);
        else if (notification) PortholePost(view, notification);
        return YES;
    }
    if (!element && focus && (claim || (window && [[mirror windowOf:ref] isEqual:window])))
        element = [self elementForRef:ref view:view];
    if (!element) {
        if (focus) PortholeSetFocusTold(view, nil);   // it went elsewhere
        return NO;
    }
    // One that went says so itself, if AppKit was ever handed it (goes). A part hidden inside an
    // editable region (Chromium rebuilds the one holding the text as it is typed in) never is:
    // it is answered and told as the region.
    if ([what isEqualToString:@"destroyed"]) {
        if ([objc_getAssociatedObject(view, &PortholeOpenMenuKey) isEqualToString:ref]) PortholeCloseMenu(view);
        [elements removeObjectForKey:ref];
        PortholeForgetToldText(view, ref);
        [element goes];
        return YES;
    }
    // Its text is the region's, told as the region's value and caret. Its making, list, name or
    // place is nobody's news: a layout change or a creation on the region, which has focus, makes
    // a reader read it all again.
    if ([element isIgnored] && [element isInsideEditable] && ![@[@"focus", @"value", @"state", @"selection", @"arrived"] containsObject:what])
        return YES;
    // Nor is the focused region's own list changing as they do, nor its size: a line made or
    // joined grows or shrinks it (a layout change on it makes VoiceOver read it all again). Its
    // frame is held, for whoever asks.
    if (([what isEqualToString:@"children"] || [what isEqualToString:@"frame"]) && PortholeIsFocusedRegion(mirror, ref))
        return YES;
    NSString *notification = PortholeAccessibilityNotificationFor(what);
    // What a reader isn't shown is told on what it is shown in its place, the view at the top.
    // Focus, a value or a caret on a part of an editable region are the region's.
    PortholeAccessibilityElement *about = [@[@"focus", @"value", @"state", @"selection", @"arrived"] containsObject:what]
        ? [element region] ?: element : element;
    id shown = [self shown:about inView:view] ?: view;
    // One shown past turned up: what it is shown in has changed, rather than been made.
    if ([what isEqualToString:@"created"] && shown != element) notification = NSAccessibilityLayoutChangedNotification;
    NSString *shownRef = shown == view ? window : [(PortholeAccessibilityElement *)shown ref];
    // A value or caret is told as what it is shown on holds: a part's event, told on its region,
    // is news only once the region's own record has changed (Review11 I1).
    NSDictionary *told = shown == view ? nil : PortholeDictionary([mirror heldRecordFor:shownRef]);
    if (focus) PortholePostFocus(view, shown, shownRef, told);
    else if (notification && PortholeTellsText(view, shownRef, what, told)) PortholePost(shown, notification);
    // A child named, or held at last: an unnamed button or focus stop above may take its name.
    PortholeAccessibilityElement *holder = [elements objectForKey:[mirror parentOf:ref] ?: @""];
    if (([what isEqualToString:@"created"] || [what isEqualToString:@"title"]) && holder &&
        [holder namesFromChildren:PortholeDictionary([mirror heldRecordFor:holder.ref])])
        PortholePost([self shown:holder inView:view] ?: view, NSAccessibilityTitleChangedNotification);
    return YES;
}

// A part of an editable region, as held: editable, under an editable parent. Chromium rebuilds
// the one holding the text on a keystroke; that moves nothing else in the window, and the frames
// a reader asks about are refreshed by the second anyway.
static BOOL PortholeIsEditablePart(PortholeAccessibilityMirror *mirror, NSString *ref) {
    return ref && PortholeHasState(PortholeDictionary([mirror heldRecordFor:ref]), @"editable") &&
           PortholeHasState(PortholeDictionary([mirror heldRecordFor:[mirror parentOf:ref]]), @"editable");
}

// The root of an editable region whose text is put together from its parts (`region`), while it
// has focus, itself or in a part. Its own list changes as its parts do (Return makes a paragraph,
// a backspace joins two): that is its text changing, told as its value and caret, and moves no
// frame a reader is shown but the region's own, which the frames' refresh by the second catches.
static BOOL PortholeIsFocusedRegion(PortholeAccessibilityMirror *mirror, NSString *ref) {
    NSDictionary *held = ref ? PortholeDictionary([mirror heldRecordFor:ref]) : nil;
    if (!PortholeHasState(held, @"editable") || ![PortholeNumber(held[@"flat"]) boolValue] || !PortholeIsText(held) ||
        PortholeHasState(PortholeDictionary([mirror heldRecordFor:[mirror parentOf:ref]]), @"editable"))
        return NO;
    NSString *at = mirror.focusedRef;
    for (NSUInteger depth = 0; depth < 16 && at; depth++, at = [mirror parentOf:at]) {
        if ([at isEqual:ref]) return YES;
        if (!PortholeHasState(PortholeDictionary([mirror heldRecordFor:at]), @"editable")) return NO;
    }
    return NO;
}

+ (void)applyEvents:(NSArray *)events toMirror:(PortholeAccessibilityMirror *)mirror {
    NSMutableOrderedSet *windows = [NSMutableOrderedSet orderedSet];
    NSString *blurred = nil;   // the focused node, said to have lost focus
    BOOL focused = NO;         // a focus event came
    for (id item in events) {
        NSDictionary *event = PortholeDictionary(item);
        if (!event) continue;
        NSString *kind = PortholeString(event[@"event"]), *ref = PortholeString(event[@"ref"]);
        if ([kind isEqualToString:@"focus"]) focused = YES;
        if ([kind isEqualToString:@"state"] && [event[@"state"] isEqual:@"focused"] && ![event[@"on"] boolValue] &&
            ref && [ref isEqual:mirror.focusedRef])
            blurred = ref;
        // Placed before the event, which may take the node out of the copy.
        BOOL moves = ([kind isEqualToString:@"children"] && !PortholeIsEditablePart(mirror, ref) &&
                      !PortholeIsFocusedRegion(mirror, ref)) ||
            ([kind isEqualToString:@"state"] && [event[@"state"] isEqual:@"showing"]);
        NSString *window = moves && ref ? [mirror windowOf:ref] : nil;
        [mirror applyEvent:event];
        if (window) [windows addObject:window];
    }
    // Focus lost with no focus event after it in the batch (a click on blank space: Chromium names
    // nothing focused): what was told focus forgets it, so focus coming back is told again. Lost
    // and found in one batch (the service sends the last of them), it is nobody's news.
    if (blurred && !focused && [blurred isEqual:mirror.focusedRef] && mirror.changed) mirror.changed(blurred, @"blur");
    for (NSString *window in windows) [mirror framesMayHaveMovedInWindow:window];
}
@end
