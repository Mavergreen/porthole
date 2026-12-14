// A Porthole window's contents as Mac accessibility sees them: elements answering from the viewer's
// copy of a Linux app's tree (the mirror), fed by a fake client that answers only when the test
// says, read through 10.9's attribute API as VoiceOver reads them.
#import <Cocoa/Cocoa.h>
#import "PortholeWindow.h"
#import "PortholeAccessibilityElement.h"
#import "PortholeAccessibilityGeometry.h"
#import "PortholeAccessibilityMirror.h"
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <objc/message.h>
#include <assert.h>
#include <stdio.h>

static double now(void) {
    static mach_timebase_info_data_t tb;
    if (!tb.denom) mach_timebase_info(&tb);
    return (double)mach_absolute_time() * tb.numer / tb.denom / 1e9;
}

// This thread's CPU seconds: what the code spent, whatever else the machine is running (a wall
// clock counts the other tests and the compiler sharing the cores under ctest -j).
static double cpuNow(void) {
    thread_basic_info_data_t info;
    mach_msg_type_number_t count = THREAD_BASIC_INFO_COUNT;
    mach_port_t thread = mach_thread_self();
    kern_return_t kr = thread_info(thread, THREAD_BASIC_INFO, (thread_info_t)&info, &count);
    mach_port_deallocate(mach_task_self(), thread);
    assert(kr == KERN_SUCCESS);
    return info.user_time.seconds + info.user_time.microseconds / 1e6 +
           info.system_time.seconds + info.system_time.microseconds / 1e6;
}

typedef NSDictionary *(^FakeAnswer)(NSDictionary *request);

// Records every request; answers them only in -serve, through `answer`. Counts the AppKit
// requests the elements bracket.
@interface FakeClient : NSObject <PortholeAccessibilitySending>
@property(copy) FakeAnswer answer;
@property(readonly) NSMutableArray *sent;
@property(readonly) NSInteger depth;
@property(readonly) NSInteger begins;   // AppKit requests bracketed, ever
@property(readonly) NSInteger questions;   // outermost ones: what the client's stats count
@end
@implementation FakeClient {
    NSMutableArray *_replies;
    NSUInteger _next;
}
- (instancetype)init {
    if ((self = [super init])) {
        _sent = [[NSMutableArray alloc] init];
        _replies = [[NSMutableArray alloc] init];
    }
    return self;
}
- (void)dealloc { [_answer release]; [_sent release]; [_replies release]; [super dealloc]; }
- (void)send:(NSDictionary *)body reply:(void (^)(NSDictionary *))reply {
    [_sent addObject:body];
    [_replies addObject:reply ? (id)[[reply copy] autorelease] : (id)[NSNull null]];
}
- (void)beginRequest { if (!_depth) _questions++; _depth++; _begins++; }
- (void)endRequest { _depth--; }
// Answers everything not yet answered, and whatever those answers send in turn.
- (void)serve {
    while (_next < _sent.count) {
        NSUInteger i = _next++;
        id block = _replies[i];
        NSDictionary *reply = _answer ? _answer(_sent[i]) : nil;
        if (block != [NSNull null]) ((void (^)(NSDictionary *))block)(reply);
    }
}
// Answers only the oldest request not yet answered.
- (void)serveNext {
    NSUInteger i = _next++;
    id block = _replies[i];
    NSDictionary *reply = _answer ? _answer(_sent[i]) : nil;
    if (block != [NSNull null]) ((void (^)(NSDictionary *))block)(reply);
}
- (NSUInteger)unanswered { return _sent.count - _next; }
- (NSArray *)sentFor:(NSString *)op {
    return [_sent filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"op == %@", op]];
}
@end

static const long Xid = 0x2a00007;
// Where the Linux window "w" is in the app's root coordinates (tests move it).
static NSPoint linuxWindowAt;
// The Linux app: ref -> record, each with its children's refs; "w" is the window.
static NSMutableDictionary *app;
// What `provisional` answers.
static NSArray *saved;
// The element the service's hit test answers (nil: none).
static NSString *serviceHit;

static NSMutableDictionary *node(NSString *ref, NSString *role, NSString *label, NSArray *extents, NSArray *children) {
    return [NSMutableDictionary dictionaryWithDictionary:@{
        @"ref": ref, @"role": role, @"subrole": [NSNull null], @"label": label ?: (id)[NSNull null],
        @"description": @"", @"value": [NSNull null], @"extents": extents,
        @"states": @[@"enabled", @"showing"], @"actions": @[], @"length": [NSNull null], @"caret": [NSNull null],
        @"selection": [NSNull null], @"children": children}];
}

static NSMutableDictionary *textField(NSString *ref, NSString *value) {
    NSMutableDictionary *r = node(ref, @"AXTextField", @"Email", @[@10, @20, @100, @30], @[]);
    [r addEntriesFromDictionary:@{@"value": value, @"length": @(value.length), @"caret": @2,
                                  @"states": @[@"editable", @"enabled", @"focusable", @"focused", @"showing"]}];
    return r;
}

static NSMutableDictionary *button(NSString *ref, NSString *label, NSArray *extents) {
    NSMutableDictionary *r = node(ref, @"AXButton", label, extents, @[]);
    r[@"states"] = @[@"enabled", @"focusable", @"showing"];
    r[@"actions"] = @[@"click"];
    return r;
}

// The app's window holding `top`, then the records in `records`.
static void buildApp(NSArray *top, NSArray *records) {
    [app release];
    app = [[NSMutableDictionary alloc] init];
    app[@"w"] = node(@"w", @"AXGroup", @"Sign In", @[@0, @0, @800, @600], top);
    for (NSDictionary *r in records) app[r[@"ref"]] = r;
    saved = nil;
}

static NSDictionary *recordOf(NSString *ref) {
    NSMutableDictionary *r = [[app[ref] mutableCopy] autorelease];
    if (!r) return nil;
    if ([ref isEqual:@"w"] && [r[@"extents"] isKindOfClass:[NSArray class]])
        r[@"extents"] = @[@(linuxWindowAt.x), @(linuxWindowAt.y), @800, @600];
    return r;
}

// The service, answering from `app`. A text's characters are 10 points wide.
static NSDictionary *serve(NSDictionary *r) {
    NSString *op = r[@"op"], *ref = r[@"ref"];
    if ([op isEqual:@"window"])
        return [r[@"xid"] isEqual:@(Xid)] ? @{@"ref": @"w", @"element": recordOf(@"w")} : @{@"ref": [NSNull null]};
    if ([op isEqual:@"provisional"]) return @{@"records": saved ?: @[]};
    if ([op isEqual:@"focus"]) return @{@"element": [NSNull null], @"ancestors": @[]};
    if ([op isEqual:@"hit"]) return @{@"element": serviceHit ? recordOf(serviceHit) : [NSNull null], @"ancestors": @[]};
    if ([op isEqual:@"element"]) return app[ref] ? @{@"element": recordOf(ref)} : @{@"gone": @YES};
    if ([op isEqual:@"subtree"]) {
        if (!app[ref]) return @{@"gone": @YES};
        NSMutableArray *records = [NSMutableArray array], *queue = [NSMutableArray arrayWithObject:ref];
        NSMutableDictionary *parents = [NSMutableDictionary dictionary];
        while (queue.count) {
            NSString *at = queue[0];
            [queue removeObjectAtIndex:0];
            NSMutableDictionary *record = [[recordOf(at) mutableCopy] autorelease];
            if (!record) continue;
            record[@"parent"] = parents[at] ?: [NSNull null];
            [records addObject:record];
            for (NSString *kid in record[@"children"]) { parents[kid] = at; [queue addObject:kid]; }
        }
        return @{@"records": records, @"truncated": @NO};
    }
    if ([op isEqual:@"extents"]) {
        NSMutableDictionary *extents = [NSMutableDictionary dictionary];
        for (NSString *at in r[@"refs"]) extents[at] = recordOf(at)[@"extents"] ?: [NSNull null];
        return @{@"extents": extents};
    }
    NSArray *box = app[ref][@"extents"];
    if ([op isEqual:@"text"]) return @{@"text": app[ref][@"fulltext"] ?: app[ref][@"value"]};
    if ([op isEqual:@"range_extents"]) {
        NSInteger start = [r[@"start"] integerValue], end = [r[@"end"] integerValue];
        return @{@"extents": @[@([box[0] integerValue] + 10 * start), box[1], @(10 * (end - start)), box[3]]};
    }
    if ([op isEqual:@"offset_at"]) return @{@"offset": @(([r[@"x"] integerValue] - [box[0] integerValue]) / 10)};
    return @{@"ok": @YES};
}

static NSMutableArray *posted;
// The mirror's and elements' clock (tests move it).
static NSTimeInterval fakeNow;
static void capturePost(id element, NSString *notification) { [posted addObject:@[element, notification]]; }

static NSArray *postedFor(id element) {
    NSMutableArray *names = [NSMutableArray array];
    for (NSArray *p in posted) if (p[0] == element) [names addObject:p[1]];
    return names;
}

typedef struct { FakeClient *client; PortholeAccessibilityMirror *mirror; PortholeWindow *window; } Fixture;

static PortholeWindow *newWindow(BOOL popup) {
    return [[[PortholeWindow alloc] initWithSession:NULL wid:popup ? 4 : 3
                                              frame:popup ? NSMakeRect(20, 30, 200, 300) : NSMakeRect(0, 0, 800, 600)
                                   overrideRedirect:popup parentTopLeft:popup ? NSMakePoint(100, 100) : NSZeroPoint
                                              title:@"Sign In" xid:Xid] autorelease];
}

// A window given a mirror (which asks the service about it at once), nothing answered yet.
static Fixture fixture(BOOL popup, FakeAnswer answer) {
    Fixture f;
    f.client = [[[FakeClient alloc] init] autorelease];
    f.client.answer = answer ?: ^NSDictionary *(NSDictionary *r) { return serve(r); };
    f.mirror = [[[PortholeAccessibilityMirror alloc] initWithClient:f.client] autorelease];
    f.window = newWindow(popup);
    __block PortholeWindow *window = f.window;
    f.mirror.changed = ^(NSString *ref, NSString *what) { [window accessibilityChanged:ref what:what claim:NO]; };
    fakeNow = 1000;
    f.mirror.clock = ^NSTimeInterval { return fakeNow; };
    f.window.accessibilityMirror = f.mirror;
    posted = [NSMutableArray array];
    PortholeAccessibilityPostNotification = capturePost;
    return f;
}

// ...and everything it asked answered: the window found, its saved structure asked for, warmed.
static Fixture served(void) {
    Fixture f = fixture(NO, nil);
    [f.client serve];
    return f;
}

static NSView *viewOf(PortholeWindow *w) { return w.nativeWindow.contentView; }

static id firstChild(PortholeWindow *w) {
    NSArray *children = [viewOf(w) accessibilityAttributeValue:NSAccessibilityChildrenAttribute];
    assert(children.count >= 1);
    return children[0];
}

static NSRect screenFrameOf(NSView *view) {
    return [view.window convertRectToScreen:[view convertRect:view.bounds toView:nil]];
}

static NSRect frameOf(id element) {
    NSPoint at = [[element accessibilityAttributeValue:NSAccessibilityPositionAttribute] pointValue];
    NSSize size = [[element accessibilityAttributeValue:NSAccessibilitySizeAttribute] sizeValue];
    return (NSRect){at, size};
}

static NSDictionary *event(NSString *kind, NSDictionary *record) {
    NSMutableDictionary *e = [[record mutableCopy] autorelease];
    [e removeObjectForKey:@"children"];
    e[@"event"] = kind;
    return e;
}

static NSMutableDictionary *atspi(NSMutableDictionary *r, NSString *role, NSArray *states);
static NSArray *elementsOf(id element, NSString *attribute);

static void test_frame_translation_tracks_window_moves(void) {
    NSRect mac = PortholeMacRectFromRoot(NSMakeRect(10, 20, 100, 30), NSZeroPoint, NSMakeRect(500, 300, 800, 600), 1);
    assert(NSEqualRects(mac, NSMakeRect(510, 300 + 600 - 20 - 30, 100, 30)));
    mac = PortholeMacRectFromRoot(NSMakeRect(10, 20, 100, 30), NSZeroPoint, NSMakeRect(40, 70, 800, 600), 1);
    assert(NSEqualRects(mac, NSMakeRect(50, 70 + 600 - 20 - 30, 100, 30)));
    NSPoint root = PortholeRootPointFromMac(NSMakePoint(515, 845), NSZeroPoint, NSMakeRect(500, 300, 800, 600), 1);
    assert(NSEqualPoints(root, NSMakePoint(15, 55)));
    // A window whose record is not at the root's corner.
    mac = PortholeMacRectFromRoot(NSMakeRect(110, 220, 100, 30), NSMakePoint(100, 200), NSMakeRect(500, 300, 800, 600), 1);
    assert(NSEqualRects(mac, NSMakeRect(510, 850, 100, 30)));

    // An element's frame follows its window across the Mac screen.
    buildApp(@[@"t1"], @[textField(@"t1", @"hello")]);
    Fixture f = served();
    id field = firstChild(f.window);
    NSRect expected = PortholeMacRectFromRoot(NSMakeRect(10, 20, 100, 30), NSZeroPoint, screenFrameOf(viewOf(f.window)), 1);
    assert(NSEqualRects(frameOf(field), expected));
    NSRect moved = f.window.nativeWindow.frame;
    moved.origin.x += 37; moved.origin.y -= 11;
    [f.window.nativeWindow setFrame:moved display:NO];
    [f.client serve];
    NSRect after = frameOf(field);
    assert(NSEqualRects(after, NSOffsetRect(expected, 37, -11)));

    // ...and its window across the app's root, once the copy hears of it: the element at the same
    // root place is now further up and left in the window.
    linuxWindowAt = NSMakePoint(5, 8);
    [f.mirror refreshFramesOfWindow:@"w"];
    [f.client serve];
    NSRect shifted = frameOf(field);
    assert(NSEqualRects(shifted, NSOffsetRect(after, -5, 8)));
    // Hit testing goes through the same translation: Mac (15, 25) in the window is root (20, 33).
    NSRect screen = screenFrameOf(viewOf(f.window));
    assert([viewOf(f.window) accessibilityHitTest:NSMakePoint(NSMinX(screen) + 15, NSMaxY(screen) - 25)] == field);
    assert([viewOf(f.window) accessibilityHitTest:NSMakePoint(NSMinX(screen) + 15, NSMaxY(screen) - 5)] == viewOf(f.window));
    linuxWindowAt = NSZeroPoint;
    assert(f.client.depth == 0);
    printf("  ok test_frame_translation_tracks_window_moves\n");
}

static void test_unknown_window_place_answers_no_frame_and_no_hit(void) {
    buildApp(@[@"t1"], @[textField(@"t1", @"hello")]);
    app[@"w"][@"extents"] = [NSNull null];   // the app doesn't say where its window is
    Fixture f = served();
    id field = firstChild(f.window);
    assert([field accessibilityAttributeValue:NSAccessibilityPositionAttribute] == nil);
    assert([field accessibilityAttributeValue:NSAccessibilitySizeAttribute] == nil);
    assert([field accessibilityAttributeValue:NSAccessibilityBoundsForRangeParameterizedAttribute
                                 forParameter:[NSValue valueWithRange:NSMakeRange(0, 1)]] == nil);
    NSRect screen = screenFrameOf(viewOf(f.window));
    assert([viewOf(f.window) accessibilityHitTest:NSMakePoint(NSMidX(screen), NSMidY(screen))] == viewOf(f.window));

    // A window the app doesn't match: an empty group, asked about again only when asked.
    f = fixture(NO, ^NSDictionary *(NSDictionary *r) {
        return [r[@"op"] isEqual:@"window"] ? @{@"ref": [NSNull null]} : serve(r);
    });
    [f.client serve];
    NSView *view = viewOf(f.window);
    assert([[f.client sentFor:@"window"] count] == 1);
    assert([[view accessibilityAttributeValue:NSAccessibilityChildrenAttribute] isEqual:@[]]);
    assert([view accessibilityHitTest:NSMakePoint(NSMidX(screen), NSMidY(screen))] == view);
    assert([view accessibilityFocusedUIElement] == view);
    assert(f.client.depth == 0);
    printf("  ok test_unknown_window_place_answers_no_frame_and_no_hit\n");
}

static void test_text_field_answers_value_and_settable(void) {
    buildApp(@[@"t1"], @[textField(@"t1", @"hello")]);
    Fixture f = fixture(NO, ^NSDictionary *(NSDictionary *r) {
        return [r[@"op"] isEqual:@"set_value"] ? @{@"ok": @NO, @"typed": @YES} : serve(r);
    });
    [f.client serve];
    id field = firstChild(f.window);
    assert([[field accessibilityAttributeValue:NSAccessibilityRoleAttribute] isEqual:NSAccessibilityTextFieldRole]);
    assert([[field accessibilityAttributeValue:NSAccessibilityValueAttribute] isEqual:@"hello"]);
    assert([field accessibilityIsAttributeSettable:NSAccessibilityValueAttribute]);
    assert([field accessibilityIsAttributeSettable:NSAccessibilitySelectedTextRangeAttribute]);
    assert([[field accessibilityAttributeValue:NSAccessibilityDescriptionAttribute] isEqual:@"Email"]);
    assert([[field accessibilityAttributeValue:NSAccessibilityNumberOfCharactersAttribute] isEqual:@5]);
    assert(NSEqualRanges([[field accessibilityAttributeValue:NSAccessibilitySelectedTextRangeAttribute] rangeValue],
                         NSMakeRange(2, 0)));
    assert([[field accessibilityAttributeValue:NSAccessibilityFocusedAttribute] boolValue]);
    assert([[field accessibilityAttributeValue:NSAccessibilityEnabledAttribute] boolValue]);
    assert([[field accessibilityAttributeValue:NSAccessibilityParentAttribute] isEqual:viewOf(f.window)]);
    assert([field accessibilityAttributeValue:NSAccessibilityWindowAttribute] == f.window.nativeWindow);
    assert([[field accessibilityAttributeNames] containsObject:NSAccessibilityNumberOfCharactersAttribute]);
    assert([[field accessibilityParameterizedAttributeNames] containsObject:NSAccessibilityStringForRangeParameterizedAttribute]);

    // Setting a value asks the app and returns; what the app refused leaves the app's value showing.
    @try {
        [field accessibilitySetValue:@"bye" forAttribute:NSAccessibilityValueAttribute];
    } @catch (NSException *e) {
        assert(!"setting a value raised");
    }
    NSDictionary *sent = [[f.client sentFor:@"set_value"] lastObject];
    assert([sent[@"ref"] isEqual:@"t1"] && [sent[@"text"] isEqual:@"bye"]);
    assert(f.client.unanswered == 1);
    [f.client serve];
    assert([[field accessibilityAttributeValue:NSAccessibilityValueAttribute] isEqual:@"hello"]);
    assert([[f.client sentFor:@"set_value"] count] == 1);   // never retried
    assert(f.client.depth == 0);
    printf("  ok test_text_field_answers_value_and_settable\n");
}

// AppKit may hand a set value in a buffer it reuses, as it hands names (c7809f6): an immutable string
// whose -copy is itself. What goes to the app is the text as it was set, sent later or not.
@interface PortholeReusedValueString : NSString {
@public
    unichar _chars[16];
    NSUInteger _length;
}
@end
@implementation PortholeReusedValueString
- (NSUInteger)length { return _length; }
- (unichar)characterAtIndex:(NSUInteger)i { return _chars[i]; }
- (id)copyWithZone:(NSZone *)zone { (void)zone; return [self retain]; }
- (void)put:(NSString *)s { _length = s.length; [s getCharacters:_chars range:NSMakeRange(0, _length)]; }
@end

static void test_a_set_value_is_sent_as_it_was_set(void) {
    buildApp(@[@"t1"], @[textField(@"t1", @"hello")]);
    Fixture f = fixture(NO, ^NSDictionary *(NSDictionary *r) { return serve(r); });
    [f.client serve];
    id field = firstChild(f.window);
    PortholeReusedValueString *typed = [[PortholeReusedValueString alloc] init];
    [typed put:@"bye"];
    [field accessibilitySetValue:typed forAttribute:NSAccessibilityValueAttribute];
    [typed put:@"AXRole"];
    [typed release];
    NSDictionary *sent = [[f.client sentFor:@"set_value"] lastObject];
    assert([sent[@"text"] isEqual:@"bye"]);
    [f.client serve];
    printf("  ok test_a_set_value_is_sent_as_it_was_set\n");
}

static NSMutableDictionary *password(void) {
    // Even a service that sends a password field's value (an older or broken image) has it dropped.
    NSMutableDictionary *secret = textField(@"p1", @"hunter22");
    secret[@"subrole"] = @"AXSecureTextField";
    secret[@"caret"] = @3;
    secret[@"selection"] = @[@0, @3];
    secret[@"length"] = @8;
    return secret;
}

static void test_password_field_reveals_only_count(void) {
    buildApp(@[@"p1"], @[password()]);
    Fixture f = served();
    id field = firstChild(f.window);
    assert([[field accessibilityAttributeValue:NSAccessibilitySubroleAttribute] isEqual:NSAccessibilitySecureTextFieldSubrole]);
    assert([field accessibilityAttributeValue:NSAccessibilityValueAttribute] == nil);
    assert([field accessibilityAttributeValue:NSAccessibilitySelectedTextAttribute] == nil);
    assert([[field accessibilityAttributeValue:NSAccessibilityNumberOfCharactersAttribute] isEqual:@8]);
    assert([field accessibilityAttributeValue:NSAccessibilityStringForRangeParameterizedAttribute
                                 forParameter:[NSValue valueWithRange:NSMakeRange(0, 3)]] == nil);
    assert([field accessibilityAttributeValue:NSAccessibilityRangeForLineParameterizedAttribute
                                 forParameter:@0] == nil);
    assert([field accessibilityIsAttributeSettable:NSAccessibilityValueAttribute]);   // fillable, never readable
    // Focus on it never fetches its text.
    [PortholeAccessibilityElement applyEvents:@[event(@"focus", password())] toMirror:f.mirror];
    [f.client serve];
    assert([[f.client sentFor:@"text"] count] == 0);
    assert([field accessibilityAttributeValue:NSAccessibilityValueAttribute] == nil);
    assert(f.client.depth == 0);
    printf("  ok test_password_field_reveals_only_count\n");
}

static void test_non_bmp_range_conversion(void) {
    NSString *text = @"a\U0001F600b";
    assert(text.length == 4);
    assert(NSEqualRanges(PortholeUTF16RangeFromCodePoints(text, 1, 2), NSMakeRange(1, 2)));
    assert(NSEqualRanges(PortholeCodePointRangeFromUTF16(text, NSMakeRange(1, 2)), NSMakeRange(1, 1)));
    assert(NSEqualRanges(PortholeUTF16RangeFromCodePoints(text, 2, 3), NSMakeRange(3, 1)));
    assert(NSEqualRanges(PortholeCodePointRangeFromUTF16(text, NSMakeRange(3, 1)), NSMakeRange(2, 1)));
    assert(NSEqualRanges(PortholeUTF16RangeFromCodePoints(text, 0, 99), NSMakeRange(0, 4)));

    // Through an element: the caret after the emoji is code point 2, UTF-16 offset 3.
    NSMutableDictionary *record = textField(@"t1", text);
    record[@"length"] = @3;
    record[@"selection"] = @[@1, @2];
    buildApp(@[@"t1"], @[record]);
    Fixture f = served();
    id field = firstChild(f.window);
    assert(NSEqualRanges([[field accessibilityAttributeValue:NSAccessibilitySelectedTextRangeAttribute] rangeValue],
                         NSMakeRange(1, 2)));
    assert([[field accessibilityAttributeValue:NSAccessibilitySelectedTextAttribute] isEqual:@"\U0001F600"]);
    [field accessibilitySetValue:[NSValue valueWithRange:NSMakeRange(3, 0)] forAttribute:NSAccessibilitySelectedTextRangeAttribute];
    NSDictionary *sent = [[f.client sentFor:@"set_selection"] lastObject];
    assert([sent[@"start"] isEqual:@2] && [sent[@"end"] isEqual:@2]);
    assert(f.client.depth == 0);
    printf("  ok test_non_bmp_range_conversion\n");
}

static void test_gone_element_answers_empty(void) {
    buildApp(@[@"t1"], @[textField(@"t1", @"hello")]);
    Fixture f = served();
    id field = [[firstChild(f.window) retain] autorelease];
    app[@"w"][@"children"] = @[];   // the app dropped it, and says its window's list changed
    [PortholeAccessibilityElement applyEvents:@[@{@"event": @"children", @"ref": @"w"}] toMirror:f.mirror];
    [f.client serve];
    assert([postedFor(field) containsObject:NSAccessibilityUIElementDestroyedNotification]);
    assert([postedFor(viewOf(f.window)) containsObject:NSAccessibilityLayoutChangedNotification]);
    NSUInteger before = f.client.sent.count;
    @try {
        assert([[field accessibilityAttributeValue:NSAccessibilityRoleAttribute] isEqual:NSAccessibilityUnknownRole]);
        assert([[field accessibilityAttributeValue:NSAccessibilityChildrenAttribute] isEqual:@[]]);
        assert([field accessibilityAttributeValue:NSAccessibilityValueAttribute] == nil);
        assert(![[field accessibilityAttributeValue:NSAccessibilityEnabledAttribute] boolValue]);
        assert(![field accessibilityIsAttributeSettable:NSAccessibilityValueAttribute]);
        [field accessibilitySetValue:@"x" forAttribute:NSAccessibilityValueAttribute];
        [field accessibilityPerformAction:NSAccessibilityPressAction];
        (void)[field accessibilityAttributeNames];
        (void)[field accessibilityActionNames];
        (void)[field accessibilityAttributeValue:NSAccessibilityBoundsForRangeParameterizedAttribute
                                    forParameter:[NSValue valueWithRange:NSMakeRange(0, 1)]];
    } @catch (NSException *e) {
        assert(!"a gone element raised");
    }
    assert(f.client.sent.count == before);
    assert([[viewOf(f.window) accessibilityAttributeValue:NSAccessibilityChildrenAttribute] isEqual:@[]]);
    assert(f.client.depth == 0);
    printf("  ok test_gone_element_answers_empty\n");
}

static void test_view_with_no_answer_is_an_empty_group_quickly(void) {
    buildApp(@[@"t1"], @[textField(@"t1", @"hello")]);
    Fixture f = fixture(NO, nil);   // never answers
    NSView *view = viewOf(f.window);
    double start = cpuNow();
    assert(![view accessibilityIsIgnored]);
    assert([[view accessibilityAttributeValue:NSAccessibilityRoleAttribute] isEqual:NSAccessibilityGroupRole]);
    assert([[view accessibilityAttributeValue:NSAccessibilityChildrenAttribute] isEqual:@[]]);
    NSRect screen = screenFrameOf(view);
    assert([view accessibilityHitTest:NSMakePoint(NSMidX(screen), NSMidY(screen))] == view);
    assert([view accessibilityFocusedUIElement] == view);
    assert(cpuNow() - start < 0.050);
    assert([[f.client sentFor:@"window"] count] == 1);   // one match on its way, not one per question
    assert(f.client.depth == 0);

    // And with nobody to ask at all.
    f.window.accessibilityMirror = nil;
    assert([[view accessibilityAttributeValue:NSAccessibilityChildrenAttribute] isEqual:@[]]);
    assert([[view accessibilityAttributeValue:NSAccessibilityRoleAttribute] isEqual:NSAccessibilityGroupRole]);
    printf("  ok test_view_with_no_answer_is_an_empty_group_quickly\n");
}

static void test_same_ref_same_element(void) {
    buildApp(@[@"t1", @"b1"], @[textField(@"t1", @"hello"), button(@"b1", @"OK", @[@0, @0, @80, @24])]);
    Fixture f = served();
    NSArray *once = [viewOf(f.window) accessibilityAttributeValue:NSAccessibilityChildrenAttribute];
    NSArray *twice = [viewOf(f.window) accessibilityAttributeValue:NSAccessibilityChildrenAttribute];
    assert(once.count == 2 && twice.count == 2);
    assert(once[0] == twice[0] && once[1] == twice[1] && once[0] != once[1]);
    assert([[f.client sentFor:@"window"] count] == 1);   // the window's ref is kept
    printf("  ok test_same_ref_same_element\n");
}

static void test_label_falls_back_to_description_and_buttons_take_titles(void) {
    NSMutableDictionary *zoom = textField(@"t1", @"");
    zoom[@"label"] = @"";
    zoom[@"description"] = @"Email address";
    buildApp(@[@"t1", @"b1"], @[zoom, button(@"b1", @"Sign In", @[@0, @0, @80, @24])]);
    Fixture f = served();
    NSArray *children = [viewOf(f.window) accessibilityAttributeValue:NSAccessibilityChildrenAttribute];
    assert([[children[0] accessibilityAttributeValue:NSAccessibilityDescriptionAttribute] isEqual:@"Email address"]);
    id b = children[1];
    assert([[b accessibilityAttributeValue:NSAccessibilityTitleAttribute] isEqual:@"Sign In"]);
    assert([b accessibilityAttributeValue:NSAccessibilityDescriptionAttribute] == nil);
    assert(![[b accessibilityAttributeNames] containsObject:NSAccessibilityNumberOfCharactersAttribute]);
    assert(![b accessibilityIsAttributeSettable:NSAccessibilityValueAttribute]);
    assert([[b accessibilityActionNames] isEqual:@[NSAccessibilityPressAction]]);
    assert([[children[0] accessibilityActionNames] isEqual:@[]]);
    assert(f.client.depth == 0);
    printf("  ok test_label_falls_back_to_description_and_buttons_take_titles\n");
}

// A button or focus stop the app left unnamed takes its description, then its tool tip, then
// the name of its one labelled child. One with nothing to go on stays unnamed: nothing made up.
static void test_unnamed_buttons_and_focus_stops_take_a_name_from_what_they_hold(void) {
    NSArray *box = @[@0, @0, @28, @28];
    NSMutableDictionary *(^unnamed)(NSString *, NSString *, NSArray *) = ^(NSString *ref, NSString *role, NSArray *kids) {
        NSMutableDictionary *r = node(ref, role, @"", box, kids);
        r[@"states"] = @[@"enabled", @"focusable", @"showing"];
        return r;
    };
    NSMutableDictionary *(^child)(NSString *, NSString *, NSString *, NSString *) =
        ^(NSString *ref, NSString *role, NSString *atspi, NSString *label) {
            NSMutableDictionary *r = node(ref, role, label, box, @[]);
            r[@"atspi_role"] = atspi;
            return r;
        };
    NSMutableDictionary *described = unnamed(@"b1", @"AXButton", @[@"i1"]);
    described[@"description"] = @"Send message";
    NSMutableDictionary *quiet = unnamed(@"g2", @"AXGroup", @[@"s2"]);
    quiet[@"states"] = @[@"enabled", @"showing"];   // not a focus stop: a container keeps its own (no) name
    buildApp(@[@"b1", @"b2", @"b3", @"b4", @"b5", @"g1", @"g2", @"g3"], @[
        described, child(@"i1", @"AXImage", @"image", @"paperclip"),
        unnamed(@"b2", @"AXButton", @[@"t2", @"i2"]), child(@"t2", @"AXGroup", @"tool tip", @"More options"),
            child(@"i2", @"AXImage", @"image", @"dots"),
        unnamed(@"b3", @"AXButton", @[@"x3", @"i3"]), child(@"x3", @"AXGroup", @"panel", @""),
            child(@"i3", @"AXImage", @"image", @"Attach"),
        unnamed(@"b4", @"AXButton", @[@"i4", @"j4"]), child(@"i4", @"AXImage", @"image", @"one"),
            child(@"j4", @"AXImage", @"image", @"two"),
        unnamed(@"b5", @"AXButton", @[]),
        unnamed(@"g1", @"AXGroup", @[]),
        quiet, child(@"s2", @"AXStaticText", @"static", @"Alice"),
        unnamed(@"g3", @"AXGroup", @[@"s3"]), child(@"s3", @"AXStaticText", @"static", @"Bob")]);
    Fixture f = served();
    NSArray *c = [viewOf(f.window) accessibilityAttributeValue:NSAccessibilityChildrenAttribute];
    assert(c.count == 8);
    assert([[c[0] accessibilityAttributeValue:NSAccessibilityTitleAttribute] isEqual:@"Send message"]);
    assert([[c[1] accessibilityAttributeValue:NSAccessibilityTitleAttribute] isEqual:@"More options"]);
    assert([[c[2] accessibilityAttributeValue:NSAccessibilityTitleAttribute] isEqual:@"Attach"]);
    assert([c[3] accessibilityAttributeValue:NSAccessibilityTitleAttribute] == nil);   // which of two?
    assert([c[4] accessibilityAttributeValue:NSAccessibilityTitleAttribute] == nil);
    assert([c[4] accessibilityAttributeValue:NSAccessibilityDescriptionAttribute] == nil);
    assert([c[5] accessibilityAttributeValue:NSAccessibilityDescriptionAttribute] == nil);   // the 28x28 focus stop
    assert([c[5] accessibilityAttributeValue:NSAccessibilityTitleAttribute] == nil);
    assert([[c[6] ref] isEqual:@"s2"]);   // a container with nothing to say shows what it holds instead
    assert([[c[7] accessibilityAttributeValue:NSAccessibilityDescriptionAttribute] isEqual:@"Bob"]);
    assert([c[7] accessibilityAttributeValue:NSAccessibilityTitleAttribute] == nil);
    assert(f.client.depth == 0);

    // A child whose record comes after the name was asked: asking fetches nothing for the name, and
    // its arrival says the button's title changed.
    buildApp(@[@"b6"], @[unnamed(@"b6", @"AXButton", @[@"i6"]), child(@"i6", @"AXImage", @"image", @"Send")]);
    __block BOOL late = YES;
    f = fixture(NO, ^NSDictionary *(NSDictionary *r) {
        if (![r[@"op"] isEqual:@"subtree"] || !late) return serve(r);
        NSMutableDictionary *w = [[recordOf(@"w") mutableCopy] autorelease], *b6 = [[recordOf(@"b6") mutableCopy] autorelease];
        w[@"parent"] = [NSNull null];
        b6[@"parent"] = @"w";
        return @{@"records": @[w, b6], @"truncated": @YES};   // i6 is listed, its record didn't come
    });
    [f.client serve];
    late = NO;
    id b6 = firstChild(f.window);
    NSUInteger sent = f.client.sent.count;
    assert([b6 accessibilityAttributeValue:NSAccessibilityTitleAttribute] == nil);
    assert(f.client.sent.count == sent);
    id i6 = elementsOf(b6, NSAccessibilityChildrenAttribute)[0];
    (void)[i6 accessibilityAttributeValue:NSAccessibilityRoleAttribute];   // a reader walks in: i6 is fetched
    [posted removeAllObjects];
    [f.client serve];
    assert([[b6 accessibilityAttributeValue:NSAccessibilityTitleAttribute] isEqual:@"Send"]);
    assert([postedFor(b6) containsObject:NSAccessibilityTitleChangedNotification]);
    printf("  ok test_unnamed_buttons_and_focus_stops_take_a_name_from_what_they_hold\n");
}

static void test_hit_and_focus_find_the_element_under_its_ancestors(void) {
    buildApp(@[@"g1"], @[node(@"g1", @"AXGroup", @"Form", @[@0, @0, @800, @600], @[@"t1"]), textField(@"t1", @"hello")]);
    Fixture f = served();
    NSView *view = viewOf(f.window);
    NSRect screen = screenFrameOf(view);
    id hit = [view accessibilityHitTest:NSMakePoint(NSMinX(screen) + 15, NSMaxY(screen) - 25)];
    assert([hit isKindOfClass:[PortholeAccessibilityElement class]] && [[hit ref] isEqual:@"t1"]);
    id group = [hit accessibilityAttributeValue:NSAccessibilityParentAttribute];
    assert([[group ref] isEqual:@"g1"]);
    assert([group accessibilityAttributeValue:NSAccessibilityParentAttribute] == view);
    assert([view accessibilityAttributeValue:NSAccessibilityChildrenAttribute][0] == group);
    assert([group accessibilityIndexOfChild:hit] == 0);
    assert([view accessibilityFocusedUIElement] == view);   // nothing focused yet
    [PortholeAccessibilityElement applyEvents:@[event(@"focus", textField(@"t1", @"hello"))] toMirror:f.mirror];
    assert([view accessibilityFocusedUIElement] == hit);
    assert([postedFor(hit) containsObject:NSAccessibilityFocusedUIElementChangedNotification]);
    assert([[f.client sentFor:@"hit"] count] == 0 && [[f.client sentFor:@"children"] count] == 0);
    assert(f.client.depth == 0);
    printf("  ok test_hit_and_focus_find_the_element_under_its_ancestors\n");
}

// A menu an app opens (Signal's chat menu) takes focus before any item does: VoiceOver then asks
// the menu which item is selected, and says nothing when it answers none. It is told the menu
// opened, as an AppKit menu tells it, and is answered with the item the app highlights.
static void test_a_focused_menu_says_it_opened_and_which_item_is_selected(void) {
    NSMutableDictionary *menu = atspi(node(@"m1", @"AXMenu", nil, @[@0, @0, @100, @80], @[@"i1", @"i2"]), @"menu",
                                      @[@"enabled", @"focusable", @"showing"]);
    NSMutableDictionary *one = atspi(node(@"i1", @"AXMenuItem", @"One", @[@0, @0, @100, @40], @[]), @"menu item",
                                     @[@"enabled", @"focusable", @"showing"]);
    NSMutableDictionary *two = atspi(node(@"i2", @"AXMenuItem", @"Two", @[@0, @40, @100, @40], @[]), @"menu item",
                                     @[@"enabled", @"focusable", @"showing"]);
    NSMutableDictionary *other = atspi(node(@"b1", @"AXButton", @"Elsewhere", @[@200, @0, @100, @40], @[]), @"push button",
                                       @[@"enabled", @"focusable", @"showing"]);
    buildApp(@[@"m1", @"b1"], @[menu, one, two, other]);
    Fixture f = served();
    NSView *view = viewOf(f.window);
    PortholeAccessibilityElement *m = [PortholeAccessibilityElement elementForRef:@"m1" view:(id)view];
    assert([[m accessibilityAttributeNames] containsObject:NSAccessibilitySelectedChildrenAttribute]);
    assert([[m accessibilityAttributeValue:NSAccessibilitySelectedChildrenAttribute] isEqual:@[]]);
    [posted removeAllObjects];
    NSMutableDictionary *focused = [[menu mutableCopy] autorelease];
    focused[@"states"] = @[@"enabled", @"focusable", @"focused", @"showing"];
    [PortholeAccessibilityElement applyEvents:@[event(@"focus", focused)] toMirror:f.mirror];
    NSArray *names = postedFor(m);
    assert([names containsObject:NSAccessibilityFocusedUIElementChangedNotification]);
    assert([names containsObject:@"AXMenuOpened"]);
    NSMutableDictionary *lit = [[two mutableCopy] autorelease];
    lit[@"states"] = @[@"enabled", @"focusable", @"focused", @"selected", @"showing"];
    [PortholeAccessibilityElement applyEvents:@[event(@"focus", lit)] toMirror:f.mirror];
    PortholeAccessibilityElement *i2 = [PortholeAccessibilityElement elementForRef:@"i2" view:(id)view];
    assert([[m accessibilityAttributeValue:NSAccessibilitySelectedChildrenAttribute] isEqual:@[i2]]);
    // Opened once, however focus goes between the menu and its items; closed once focus leaves them,
    // as AppKit pairs the two.
    [PortholeAccessibilityElement applyEvents:@[event(@"focus", focused)] toMirror:f.mirror];
    NSUInteger opened = 0, closed = 0;
    for (NSString *name in postedFor(m)) {
        if ([name isEqual:@"AXMenuOpened"]) opened++;
        if ([name isEqual:@"AXMenuClosed"]) closed++;
    }
    assert(opened == 1 && closed == 0);
    NSMutableDictionary *away = [[other mutableCopy] autorelease];
    away[@"states"] = @[@"enabled", @"focusable", @"focused", @"showing"];
    [PortholeAccessibilityElement applyEvents:@[event(@"focus", away)] toMirror:f.mirror];
    closed = 0;
    for (NSString *name in postedFor(m)) if ([name isEqual:@"AXMenuClosed"]) closed++;
    assert(closed == 1);
    assert(f.client.depth == 0);
    printf("  ok test_a_focused_menu_says_it_opened_and_which_item_is_selected\n");
}

static void test_focus_event_posts_notification(void) {
    buildApp(@[@"t1", @"g1"], @[textField(@"t1", @"hello"), node(@"g1", @"AXGroup", @"More", @[@0, @300, @800, @300], @[@"t2"]),
                                textField(@"t2", @"")]);
    Fixture f = served();
    id field = firstChild(f.window);
    [posted removeAllObjects];
    NSMutableDictionary *record = textField(@"t1", @"hello");
    [PortholeAccessibilityElement applyEvents:@[event(@"focus", record)] toMirror:f.mirror];
    record[@"caret"] = @3;
    [PortholeAccessibilityElement applyEvents:@[event(@"caret", record)] toMirror:f.mirror];
    record[@"value"] = @"hello!";
    record[@"length"] = @6;
    [PortholeAccessibilityElement applyEvents:@[event(@"text", record)] toMirror:f.mirror];
    NSArray *names = postedFor(field);
    assert([names containsObject:NSAccessibilityFocusedUIElementChangedNotification]);
    assert([names containsObject:NSAccessibilitySelectedTextChangedNotification]);
    assert([names containsObject:NSAccessibilityValueChangedNotification]);
    assert([[field accessibilityAttributeValue:NSAccessibilityValueAttribute] isEqual:@"hello!"]);
    assert([f.window knowsAccessibilityRef:@"t1"] && ![f.window knowsAccessibilityRef:@"t2"]);

    // Focus on an element nobody has asked about yet still names it.
    [posted removeAllObjects];
    [PortholeAccessibilityElement applyEvents:@[event(@"focus", textField(@"t2", @""))] toMirror:f.mirror];
    assert(posted.count == 1 && [[posted[0][0] ref] isEqual:@"t2"] &&
           [posted[0][1] isEqual:NSAccessibilityFocusedUIElementChangedNotification]);
    assert([f.window knowsAccessibilityRef:@"t2"]);
    printf("  ok test_focus_event_posts_notification\n");
}

// Signal's composer: a contenteditable the service presents as a text area, whatever its AT-SPI
// role. It answers the text attributes, and typing in it posts what readers echo.
static void test_editable_composer_echoes_typing(void) {
    NSMutableDictionary *composer = textField(@"c1", @"hi");
    composer[@"role"] = NSAccessibilityTextAreaRole;
    composer[@"atspi_role"] = @"section";
    composer[@"label"] = @"Message";
    composer[@"states"] = @[@"editable", @"enabled", @"focusable", @"multi line", @"sensitive", @"showing"];
    buildApp(@[@"c1"], @[composer]);
    Fixture f = served();
    id field = firstChild(f.window);
    assert([[field accessibilityAttributeValue:NSAccessibilityRoleAttribute] isEqual:NSAccessibilityTextAreaRole]);
    for (NSString *a in @[NSAccessibilityValueAttribute, NSAccessibilitySelectedTextRangeAttribute,
                          NSAccessibilityNumberOfCharactersAttribute, NSAccessibilityInsertionPointLineNumberAttribute])
        assert([[field accessibilityAttributeNames] containsObject:a]);
    assert([field accessibilityIsAttributeSettable:NSAccessibilityValueAttribute]);
    [posted removeAllObjects];
    NSMutableDictionary *record = [[composer mutableCopy] autorelease];
    record[@"states"] = @[@"editable", @"enabled", @"focusable", @"focused", @"multi line", @"sensitive", @"showing"];
    [PortholeAccessibilityElement applyEvents:@[event(@"focus", record)] toMirror:f.mirror];
    record[@"value"] = @"hi\nyo";
    record[@"length"] = @5;
    record[@"caret"] = @5;
    [PortholeAccessibilityElement applyEvents:@[event(@"text", record)] toMirror:f.mirror];
    [PortholeAccessibilityElement applyEvents:@[event(@"caret", record)] toMirror:f.mirror];
    [f.client serve];
    NSArray *names = postedFor(field);
    assert([names containsObject:NSAccessibilityValueChangedNotification]);
    assert([names containsObject:NSAccessibilitySelectedTextChangedNotification]);
    assert([[field accessibilityAttributeValue:NSAccessibilityValueAttribute] isEqual:@"hi\nyo"]);
    assert([[field accessibilityAttributeValue:NSAccessibilityNumberOfCharactersAttribute] isEqual:@5]);
    assert(NSEqualRanges([[field accessibilityAttributeValue:NSAccessibilitySelectedTextRangeAttribute] rangeValue],
                         NSMakeRange(5, 0)));
    assert([[field accessibilityAttributeValue:NSAccessibilityInsertionPointLineNumberAttribute] isEqual:@1]);
    SEL gate = NSSelectorFromString(@"accessibilitySupportsNotifications");
    assert(((BOOL (*)(id, SEL))objc_msgSend)(field, gate));
    assert(f.client.depth == 0);
    printf("  ok test_editable_composer_echoes_typing\n");
}

// The parts inside an editable region (Blink and Gecko make every node in it editable) are passed
// over: a reader is on the text area, which holds their text, and hears typing there. So is text
// inside it that isn't editable, a placeholder, which the text area answers as its placeholder. A
// part that takes focus is shown for what it is, but focus on it, and what it posts, is the text
// area's, whose text holds its own.
static void test_the_parts_of_an_editable_are_its_own(void) {
    NSMutableDictionary *composer = textField(@"c1", @"draft site");
    composer[@"role"] = NSAccessibilityTextAreaRole;
    composer[@"label"] = @"Message";
    composer[@"placeholder"] = @"Message Alice";
    composer[@"flat"] = @YES;   // its text is put together from its parts'
    composer[@"states"] = @[@"editable", @"enabled", @"focusable", @"multi line", @"sensitive", @"showing"];
    composer[@"children"] = @[@"s1", @"p1"];
    NSMutableDictionary *hint = atspi(node(@"s1", @"AXGroup", nil, @[@10, @20, @100, @30], @[@"h1"]), @"section", nil);
    NSMutableDictionary *said = atspi(node(@"h1", @"AXStaticText", @"Message Alice", @[@10, @20, @100, @30], @[]), @"static", nil);
    NSMutableDictionary *para = atspi(node(@"p1", @"AXGroup", nil, @[@10, @20, @100, @30], @[@"l1"]), @"paragraph",
                                      @[@"editable", @"enabled", @"showing"]);
    NSMutableDictionary *link = atspi(node(@"l1", @"AXLink", @"site", @[@60, @20, @40, @30], @[]), @"link",
                                      @[@"editable", @"enabled", @"focusable", @"showing"]);
    link[@"actions"] = @[@"jump"];
    buildApp(@[@"c1"], @[composer, hint, said, para, link]);
    Fixture f = served();
    NSView *view = viewOf(f.window);
    id field = firstChild(f.window);
    assert([[field ref] isEqual:@"c1"]);
    assert([[field accessibilityAttributeNames] containsObject:NSAccessibilityPlaceholderValueAttribute]);
    assert([[field accessibilityAttributeValue:NSAccessibilityPlaceholderValueAttribute] isEqual:@"Message Alice"]);
    assert([[field accessibilityAttributeValue:NSAccessibilityValueAttribute] isEqual:@"draft site"]);
    PortholeAccessibilityElement *inner = [PortholeAccessibilityElement elementForRef:@"l1" view:(id)view];
    assert([elementsOf(field, NSAccessibilityChildrenAttribute) isEqual:@[inner]]);   // only the part that takes focus
    assert(![inner accessibilityIsIgnored]);
    for (NSString *ref in @[@"p1", @"s1", @"h1"])
        assert([[PortholeAccessibilityElement elementForRef:ref view:(id)view] accessibilityIsIgnored]);
    NSRect screen = screenFrameOf(view);
    assert([view accessibilityHitTest:NSMakePoint(NSMinX(screen) + 15, NSMaxY(screen) - 25)] == field);
    // Focus and typing on a part are the text area's.
    [posted removeAllObjects];
    NSMutableDictionary *focused = [[link mutableCopy] autorelease];
    focused[@"states"] = @[@"editable", @"enabled", @"focusable", @"focused", @"showing"];
    [PortholeAccessibilityElement applyEvents:@[event(@"focus", focused)] toMirror:f.mirror];
    assert([view accessibilityFocusedUIElement] == field);
    assert([postedFor(field) containsObject:NSAccessibilityFocusedUIElementChangedNotification]);
    assert(postedFor(inner).count == 0);
    focused[@"caret"] = @1;
    focused[@"length"] = @4;
    // The service sends the focused part's record, then its region's (its caret in the whole text).
    NSMutableDictionary *whole = [[composer mutableCopy] autorelease];
    whole[@"caret"] = @7;
    [PortholeAccessibilityElement applyEvents:@[event(@"caret", focused), event(@"caret", whole)] toMirror:f.mirror];
    assert([postedFor(field) isEqual:(@[NSAccessibilityFocusedUIElementChangedNotification,
                                         NSAccessibilitySelectedTextChangedNotification])]);
    assert(postedFor(inner).count == 0);
    assert(f.client.depth == 0);
    printf("  ok test_the_parts_of_an_editable_are_its_own\n");
}

// Signal's composer, as live: an editable multi-line root holding a non-editable section with the
// placeholder's static, and an editable section with the editable static typed in. The service
// sends typing there as the root's record, its text put together from its parts: the text area's
// value, caret and line follow, told on it; nothing inside it is shown.
static void test_typing_in_signals_composer_is_heard_on_it(void) {
    NSMutableDictionary *composer = textField(@"c1", @"");
    composer[@"role"] = NSAccessibilityTextAreaRole;
    composer[@"atspi_role"] = @"section";
    composer[@"label"] = @"Message";
    composer[@"placeholder"] = @"Message Alice";
    composer[@"flat"] = @YES;
    composer[@"caret"] = @0;
    composer[@"states"] = @[@"editable", @"enabled", @"focusable", @"focused", @"multi line", @"showing"];
    composer[@"children"] = @[@"s1", @"s2"];
    buildApp(@[@"c1"], @[composer,
        atspi(node(@"s1", @"AXGroup", nil, @[@10, @20, @100, @30], @[@"h1"]), @"section", nil),
        atspi(node(@"h1", @"AXStaticText", @"Message Alice", @[@10, @20, @100, @30], @[]), @"static", nil),
        atspi(node(@"s2", @"AXGroup", nil, @[@10, @20, @100, @30], @[@"e1"]), @"section", @[@"editable", @"enabled", @"showing"]),
        atspi(node(@"e1", @"AXStaticText", nil, @[@10, @20, @100, @30], @[]), @"static", @[@"editable", @"enabled", @"showing"])]);
    Fixture f = served();
    id field = firstChild(f.window);
    assert([elementsOf(field, NSAccessibilityChildrenAttribute) isEqual:@[]]);
    [posted removeAllObjects];
    NSMutableDictionary *typed = [[composer mutableCopy] autorelease];
    typed[@"value"] = @"hi\nyo";
    typed[@"length"] = @5;
    typed[@"caret"] = @4;
    [PortholeAccessibilityElement applyEvents:@[event(@"text", typed), event(@"caret", typed)] toMirror:f.mirror];
    assert([postedFor(field) containsObject:NSAccessibilityValueChangedNotification]);
    assert([postedFor(field) containsObject:NSAccessibilitySelectedTextChangedNotification]);
    assert([[field accessibilityAttributeValue:NSAccessibilityValueAttribute] isEqual:@"hi\nyo"]);
    assert(NSEqualRanges([[field accessibilityAttributeValue:NSAccessibilitySelectedTextRangeAttribute] rangeValue],
                         NSMakeRange(4, 0)));
    assert([[field accessibilityAttributeValue:NSAccessibilityInsertionPointLineNumberAttribute] isEqual:@1]);
    assert([[field accessibilityAttributeValue:NSAccessibilityPlaceholderValueAttribute] isEqual:@"Message Alice"]);
    assert(f.client.depth == 0);
    printf("  ok test_typing_in_signals_composer_is_heard_on_it\n");
}

// Typing a space or a backspace in Signal's composer made VoiceOver read the whole field again, not
// the word or the character. Chromium rebuilds the static holding the text on such keystrokes
// (destroyed, created, its section's children changed) and says focus again on the region that
// has it. While the region keeps focus, a keystroke is told on it as its value and its caret, once
// each: never focus again on what has it, nor a layout change or a creation for its hidden parts.
static void test_a_keystroke_that_rebuilds_the_composer_is_told_once(void) {
    NSMutableDictionary *composer = textField(@"c1", @"hi");
    composer[@"role"] = NSAccessibilityTextAreaRole;
    composer[@"atspi_role"] = @"section";
    composer[@"label"] = @"Message";
    composer[@"flat"] = @YES;
    composer[@"states"] = @[@"editable", @"enabled", @"focusable", @"focused", @"multi line", @"showing"];
    composer[@"children"] = @[@"s2"];
    buildApp(@[@"c1"], @[composer,
        atspi(node(@"s2", @"AXGroup", nil, @[@10, @20, @100, @30], @[@"e1"]), @"paragraph", @[@"editable", @"enabled", @"showing"]),
        atspi(node(@"e1", @"AXStaticText", @"hi", @[@10, @20, @20, @30], @[]), @"static", @[@"editable", @"enabled", @"showing"])]);
    Fixture f = served();
    NSView *view = viewOf(f.window);
    [PortholeAccessibilityElement applyEvents:@[event(@"focus", composer)] toMirror:f.mirror];
    id field = [view accessibilityFocusedUIElement];
    assert([[field ref] isEqual:@"c1"]);
    (void)[field accessibilityAttributeValue:NSAccessibilityValueAttribute];   // a reader is on it
    NSArray *typed = @[@"hi ", @"hi"];   // a space, then a backspace
    NSUInteger extents = [[f.client sentFor:@"extents"] count];
    for (NSUInteger key = 0; key < typed.count; key++) {
        [posted removeAllObjects];
        NSString *was = [NSString stringWithFormat:@"e%lu", (unsigned long)key + 1];
        NSString *now = [NSString stringWithFormat:@"e%lu", (unsigned long)key + 2];
        for (NSString *part in @[@"s2", was])   // as a reader's walk, or a hit, makes them
            assert([[PortholeAccessibilityElement elementForRef:part view:(id)view] accessibilityIsIgnored]);
        [app removeObjectForKey:was];
        app[now] = atspi(node(now, @"AXStaticText", typed[key], @[@10, @20, @30, @30], @[]), @"static",
                         @[@"editable", @"enabled", @"showing"]);
        app[@"s2"][@"children"] = @[now];
        NSMutableDictionary *record = [[composer mutableCopy] autorelease];
        record[@"value"] = typed[key];
        record[@"length"] = @([typed[key] length]);
        record[@"caret"] = @([typed[key] length]);
        app[@"c1"] = record;
        [PortholeAccessibilityElement applyEvents:@[@{@"event": @"children", @"ref": @"s2"}, event(@"text", record),
                                                    event(@"caret", record), event(@"focus", record)] toMirror:f.mirror];
        [f.client serve];
        fakeNow += 0.1;
        [f.client serve];
        NSMutableArray *names = [NSMutableArray array];
        for (NSArray *p in posted)
            [names addObject:[NSString stringWithFormat:@"%@ %@", [p[0] respondsToSelector:@selector(ref)] ? [p[0] ref] : @"view", p[1]]];
        fprintf(stderr, "  keystroke %lu posted: %s\n", (unsigned long)key, names.description.UTF8String);
        assert([names isEqual:(@[@"c1 AXValueChanged", @"c1 AXSelectedTextChanged"])]);
        assert([[field accessibilityAttributeValue:NSAccessibilityValueAttribute] isEqual:typed[key]]);
    }
    // Review5 M2: Return makes a paragraph, a change in the region's own list: told the same way.
    [posted removeAllObjects];
    app[@"s3"] = atspi(node(@"s3", @"AXGroup", nil, @[@10, @50, @100, @30], @[]), @"paragraph", @[@"editable", @"enabled", @"showing"]);
    NSMutableDictionary *record = [[composer mutableCopy] autorelease];
    [record addEntriesFromDictionary:@{@"value": @"hi\n", @"length": @3, @"caret": @3, @"children": @[@"s2", @"s3"]}];
    app[@"c1"] = record;
    [PortholeAccessibilityElement applyEvents:@[@{@"event": @"children", @"ref": @"c1"}, event(@"text", record),
                                                event(@"caret", record), event(@"focus", record)] toMirror:f.mirror];
    [f.client serve];
    fakeNow += 0.1;
    [f.client serve];
    NSMutableArray *names = [NSMutableArray array];
    for (NSArray *p in posted)
        [names addObject:[NSString stringWithFormat:@"%@ %@", [p[0] respondsToSelector:@selector(ref)] ? [p[0] ref] : @"view", p[1]]];
    fprintf(stderr, "  Return posted: %s\n", names.description.UTF8String);
    assert([names isEqual:(@[@"c1 AXValueChanged", @"c1 AXSelectedTextChanged"])]);
    assert([[f.mirror heldChildrenOf:@"c1"] isEqual:(@[@"s2", @"s3"])]);   // its list is held anew all the same
    // Nor does a rebuilt part move the window's frames: they are refreshed as ever, by the second.
    assert([[f.client sentFor:@"extents"] count] == extents);
    assert(f.client.depth == 0);
    printf("  ok test_a_keystroke_that_rebuilds_the_composer_is_told_once\n");
}

// K4: in the sixth run, the one backspace that deleted the line break re-read the whole field; the
// other 22 echoed the character. Deleting the break joins two blocks: Chromium drops the second
// paragraph (the region's own list changes), rebuilds the first's text, and the composer, a line
// shorter, shrinks. Round 5's rules hold for it: told on the region as its value and caret, once
// each; never focus again, nor a layout change, for what happened inside it.
static void test_deleting_a_line_break_is_told_as_a_keystroke(void) {
    NSMutableDictionary *composer = textField(@"c1", @"hi\nyo");
    composer[@"role"] = NSAccessibilityTextAreaRole;
    composer[@"atspi_role"] = @"section";
    composer[@"label"] = @"Message";
    composer[@"flat"] = @YES;
    composer[@"caret"] = @3;
    composer[@"length"] = @5;
    composer[@"extents"] = @[@10, @20, @100, @60];   // two lines
    composer[@"states"] = @[@"editable", @"enabled", @"focusable", @"focused", @"multi line", @"showing"];
    composer[@"children"] = @[@"s2", @"s3"];
    NSArray *editable = @[@"editable", @"enabled", @"showing"];
    buildApp(@[@"c1"], @[composer,
        atspi(node(@"s2", @"AXGroup", nil, @[@10, @20, @100, @30], @[@"e1"]), @"paragraph", editable),
        atspi(node(@"e1", @"AXStaticText", @"hi", @[@10, @20, @20, @30], @[]), @"static", editable),
        atspi(node(@"s3", @"AXGroup", nil, @[@10, @50, @100, @30], @[@"e2"]), @"paragraph", editable),
        atspi(node(@"e2", @"AXStaticText", @"yo", @[@10, @50, @20, @30], @[]), @"static", editable)]);
    Fixture f = served();
    NSView *view = viewOf(f.window);
    [PortholeAccessibilityElement applyEvents:@[event(@"focus", composer)] toMirror:f.mirror];
    id field = [view accessibilityFocusedUIElement];
    assert([[field ref] isEqual:@"c1"]);
    (void)[field accessibilityAttributeValue:NSAccessibilityValueAttribute];   // a reader is on it
    for (NSString *part in @[@"s2", @"e1", @"s3", @"e2"])   // as a reader's walk, or a hit, makes them
        assert([[PortholeAccessibilityElement elementForRef:part view:(id)view] accessibilityIsIgnored]);
    [f.client serve];
    [posted removeAllObjects];
    // Backspace at the start of "yo": one paragraph, "hiyo", a line shorter.
    [app removeObjectForKey:@"s3"];
    [app removeObjectForKey:@"e2"];
    [app removeObjectForKey:@"e1"];
    app[@"e3"] = atspi(node(@"e3", @"AXStaticText", @"hiyo", @[@10, @20, @40, @30], @[]), @"static", editable);
    app[@"s2"][@"children"] = @[@"e3"];
    NSMutableDictionary *record = [[composer mutableCopy] autorelease];
    [record addEntriesFromDictionary:@{@"value": @"hiyo", @"length": @4, @"caret": @2,
                                       @"extents": @[@10, @20, @100, @30], @"children": @[@"s2"]}];
    app[@"c1"] = record;
    NSDictionary *off = @{@"event": @"state", @"ref": @"c1", @"state": @"focused", @"on": @NO};
    [PortholeAccessibilityElement applyEvents:@[@{@"event": @"children", @"ref": @"c1"},
                                                @{@"event": @"children", @"ref": @"s2"}, event(@"text", record),
                                                event(@"caret", record), off, event(@"focus", record)] toMirror:f.mirror];
    [f.client serve];
    fakeNow += 1.1;   // and the frames' refresh after it
    [f.client serve];
    NSMutableArray *names = [NSMutableArray array];
    for (NSArray *p in posted)
        [names addObject:[NSString stringWithFormat:@"%@ %@", [p[0] respondsToSelector:@selector(ref)] ? [p[0] ref] : @"view", p[1]]];
    fprintf(stderr, "  deleting the break posted: %s\n", names.description.UTF8String);
    assert([names isEqual:(@[@"c1 AXValueChanged", @"c1 AXSelectedTextChanged"])]);
    assert([[field accessibilityAttributeValue:NSAccessibilityValueAttribute] isEqual:@"hiyo"]);
    assert([[f.mirror heldChildrenOf:@"c1"] isEqual:@[@"s2"]]);
    // Its new size is held, for whoever asks.
    assert([[f.mirror heldRecordFor:@"c1"][@"extents"] isEqual:(@[@10, @20, @100, @30])]);
    assert(f.client.depth == 0);
    printf("  ok test_deleting_a_line_break_is_told_as_a_keystroke\n");
}

// Eighth run, defect 1: each keystroke was told on the composer twice, the edited part's event and
// the region's own, ~37 ms apart with the same value and caret; VoiceOver answered the second with
// the word so far. A value or a caret is told once: never again while it is what was last told.
static void test_a_keystroke_told_by_a_part_and_its_region_is_posted_once(void) {
    NSMutableDictionary *composer = textField(@"c1", @"");
    composer[@"role"] = NSAccessibilityTextAreaRole;
    composer[@"atspi_role"] = @"section";
    composer[@"label"] = @"Message";
    composer[@"flat"] = @YES;
    composer[@"caret"] = @0;
    composer[@"states"] = @[@"editable", @"enabled", @"focusable", @"focused", @"multi line", @"showing"];
    composer[@"children"] = @[@"s2"];
    NSArray *editable = @[@"editable", @"enabled", @"showing"];
    NSMutableDictionary *part = atspi(node(@"e1", @"AXStaticText", nil, @[@10, @20, @20, @30], @[]), @"static", editable);
    [part addEntriesFromDictionary:@{@"value": @"", @"length": @0, @"caret": @0}];
    buildApp(@[@"c1"], @[composer, atspi(node(@"s2", @"AXGroup", nil, @[@10, @20, @100, @30], @[@"e1"]), @"paragraph", editable),
                         part]);
    Fixture f = served();
    NSView *view = viewOf(f.window);
    [PortholeAccessibilityElement applyEvents:@[event(@"focus", composer)] toMirror:f.mirror];
    id field = [view accessibilityFocusedUIElement];
    assert([[field ref] isEqual:@"c1"]);
    for (NSString *ref in @[@"s2", @"e1"])   // as a reader's walk, or a hit, makes them
        assert([[PortholeAccessibilityElement elementForRef:ref view:(id)view] accessibilityIsIgnored]);
    [f.client serve];
    // value, caret: each step's part event then region event, as two batches.
    NSArray *steps = @[@[@"a", @1], @[@"ab", @2], @[@"a", @1], @[@"a", @0]];
    NSArray *expected = @[@[@"c1 AXValueChanged", @"c1 AXSelectedTextChanged"],
                          @[@"c1 AXValueChanged", @"c1 AXSelectedTextChanged"],
                          @[@"c1 AXValueChanged", @"c1 AXSelectedTextChanged"],   // a backspace
                          @[@"c1 AXSelectedTextChanged"]];                         // a caret move
    for (NSUInteger step = 0; step < steps.count; step++) {
        [posted removeAllObjects];
        NSString *value = steps[step][0];
        NSNumber *caret = steps[step][1];
        NSDictionary *typed = @{@"value": value, @"length": @(value.length), @"caret": caret};
        NSMutableDictionary *p = [[part mutableCopy] autorelease], *r = [[composer mutableCopy] autorelease];
        [p addEntriesFromDictionary:typed];
        [r addEntriesFromDictionary:typed];
        app[@"e1"] = p;
        app[@"c1"] = r;
        NSString *kind = [value isEqual:[f.mirror heldRecordFor:@"c1"][@"value"]] ? @"caret" : @"text";
        [PortholeAccessibilityElement applyEvents:@[event(kind, p)] toMirror:f.mirror];
        [PortholeAccessibilityElement applyEvents:@[event(kind, r)] toMirror:f.mirror];
        [f.client serve];
        NSMutableArray *names = [NSMutableArray array];
        for (NSArray *pair in posted)
            [names addObject:[NSString stringWithFormat:@"%@ %@", [pair[0] respondsToSelector:@selector(ref)] ? [pair[0] ref] : @"view", pair[1]]];
        fprintf(stderr, "  step %lu posted: %s\n", (unsigned long)step, names.description.UTF8String);
        assert([names isEqual:expected[step]]);
        assert([[field accessibilityAttributeValue:NSAccessibilityValueAttribute] isEqual:value]);
    }
    assert(f.client.depth == 0);
    printf("  ok test_a_keystroke_told_by_a_part_and_its_region_is_posted_once\n");
}

// Review11 I1: after a Shift-Return, focus on the second paragraph's text: its own record (its
// paragraph, its caret in it) and its region's (the whole text, the caret in that) differ. Either
// order, a keystroke or a caret move is told once, on the region, with the region's text.
static void test_a_part_and_its_region_in_two_paragraphs_are_told_once(void) {
    for (NSUInteger order = 0; order < 2; order++) {
        NSMutableDictionary *composer = textField(@"c1", @"hi\nyo");
        composer[@"role"] = NSAccessibilityTextAreaRole;
        composer[@"atspi_role"] = @"section";
        composer[@"label"] = @"Message";
        composer[@"flat"] = @YES;
        composer[@"caret"] = @5;
        composer[@"states"] = @[@"editable", @"enabled", @"focusable", @"multi line", @"showing"];
        composer[@"children"] = @[@"s2", @"s3"];
        NSArray *editable = @[@"editable", @"enabled", @"showing"];
        NSMutableDictionary *first = atspi(node(@"e1", @"AXStaticText", nil, @[@10, @20, @20, @30], @[]), @"static", editable);
        [first addEntriesFromDictionary:@{@"value": @"hi", @"length": @2}];
        NSMutableDictionary *part = atspi(node(@"e2", @"AXStaticText", nil, @[@10, @50, @20, @30], @[]), @"static",
                                          @[@"editable", @"enabled", @"focusable", @"focused", @"showing"]);
        [part addEntriesFromDictionary:@{@"value": @"yo", @"length": @2, @"caret": @2}];
        buildApp(@[@"c1"], @[composer,
            atspi(node(@"s2", @"AXGroup", nil, @[@10, @20, @100, @30], @[@"e1"]), @"paragraph", editable), first,
            atspi(node(@"s3", @"AXGroup", nil, @[@10, @50, @100, @30], @[@"e2"]), @"paragraph", editable), part]);
        Fixture f = served();
        NSView *view = viewOf(f.window);
        // Focus on the part, then its region's record as text, as the service sends them.
        [PortholeAccessibilityElement applyEvents:@[event(@"focus", part), event(@"text", composer)] toMirror:f.mirror];
        id field = [view accessibilityFocusedUIElement];
        assert([[field ref] isEqual:@"c1"]);
        for (NSString *ref in @[@"s2", @"e1", @"s3"])
            assert([[PortholeAccessibilityElement elementForRef:ref view:(id)view] accessibilityIsIgnored]);
        (void)[PortholeAccessibilityElement elementForRef:@"e2" view:(id)view];
        [f.client serve];
        // part value, part caret, region value, region caret
        NSArray *steps = @[@[@"yo!", @3, @"hi\nyo!", @6], @[@"yo!?", @4, @"hi\nyo!?", @7], @[@"yo!?", @2, @"hi\nyo!?", @5]];
        NSArray *expected = @[@[@"c1 AXValueChanged", @"c1 AXSelectedTextChanged"],
                              @[@"c1 AXValueChanged", @"c1 AXSelectedTextChanged"],
                              @[@"c1 AXSelectedTextChanged"]];   // a caret move
        for (NSUInteger step = 0; step < steps.count; step++) {
            [posted removeAllObjects];
            NSArray *s = steps[step];
            NSMutableDictionary *p = [[part mutableCopy] autorelease], *r = [[composer mutableCopy] autorelease];
            [p addEntriesFromDictionary:@{@"value": s[0], @"length": @([s[0] length]), @"caret": s[1]}];
            [r addEntriesFromDictionary:@{@"value": s[2], @"length": @([s[2] length]), @"caret": s[3]}];
            app[@"e2"] = p;
            app[@"c1"] = r;
            NSString *kind = [s[2] isEqual:[f.mirror heldRecordFor:@"c1"][@"value"]] ? @"caret" : @"text";
            NSArray *batches = order == 0 ? @[event(kind, p), event(kind, r)] : @[event(kind, r), event(kind, p)];
            for (NSDictionary *batch in batches) [PortholeAccessibilityElement applyEvents:@[batch] toMirror:f.mirror];
            [f.client serve];
            NSMutableArray *names = [NSMutableArray array];
            for (NSArray *pair in posted)
                [names addObject:[NSString stringWithFormat:@"%@ %@", [pair[0] respondsToSelector:@selector(ref)] ? [pair[0] ref] : @"view", pair[1]]];
            fprintf(stderr, "  order %lu step %lu posted: %s\n", (unsigned long)order, (unsigned long)step, names.description.UTF8String);
            assert([names isEqual:expected[step]]);
            assert([[field accessibilityAttributeValue:NSAccessibilityValueAttribute] isEqual:s[2]]);
            assert(NSEqualRanges([[field accessibilityAttributeValue:NSAccessibilitySelectedTextRangeAttribute] rangeValue],
                                 NSMakeRange([s[3] unsignedIntegerValue], 0)));
        }
        assert(f.client.depth == 0);
    }
    printf("  ok test_a_part_and_its_region_in_two_paragraphs_are_told_once\n");
}

// Review11 M2: a state flipping on a text whose text and caret stay as they were is still told.
static void test_a_state_change_on_a_text_is_told(void) {
    buildApp(@[@"t1"], @[textField(@"t1", @"hello")]);
    Fixture f = served();
    [PortholeAccessibilityElement applyEvents:@[event(@"focus", textField(@"t1", @"hello"))] toMirror:f.mirror];
    id field = [viewOf(f.window) accessibilityFocusedUIElement];
    assert([[field ref] isEqual:@"t1"]);
    [f.client serve];
    [posted removeAllObjects];
    [PortholeAccessibilityElement applyEvents:@[@{@"event": @"state", @"ref": @"t1", @"state": @"expanded", @"on": @YES}]
                                    toMirror:f.mirror];
    assert([postedFor(field) isEqual:@[NSAccessibilityValueChangedNotification]]);
    [posted removeAllObjects];
    [PortholeAccessibilityElement applyEvents:@[@{@"event": @"state", @"ref": @"t1", @"state": @"expanded", @"on": @NO}]
                                    toMirror:f.mirror];
    assert([postedFor(field) isEqual:@[NSAccessibilityValueChangedNotification]]);
    printf("  ok test_a_state_change_on_a_text_is_told\n");
}

// Review5 M4: a click on blank page space blurs the field, and Chromium names nothing as focused
// (the body takes no focus); a click back in focuses it again. That return is told: the field's
// losing focus, alone, forgets that it was told. Lost and found again in one batch, it isn't.
static void test_focus_coming_back_after_a_blur_nobody_took_is_told(void) {
    buildApp(@[@"t1"], @[textField(@"t1", @"hello")]);
    Fixture f = served();
    NSView *view = viewOf(f.window);
    NSDictionary *off = @{@"event": @"state", @"ref": @"t1", @"state": @"focused", @"on": @NO};
    [PortholeAccessibilityElement applyEvents:@[event(@"focus", app[@"t1"])] toMirror:f.mirror];
    id field = [view accessibilityFocusedUIElement];
    assert([postedFor(field) isEqual:@[NSAccessibilityFocusedUIElementChangedNotification]]);
    [posted removeAllObjects];
    [PortholeAccessibilityElement applyEvents:@[off, event(@"focus", app[@"t1"])] toMirror:f.mirror];
    assert(![postedFor(field) containsObject:NSAccessibilityFocusedUIElementChangedNotification]);
    [PortholeAccessibilityElement applyEvents:@[off] toMirror:f.mirror];
    [PortholeAccessibilityElement applyEvents:@[event(@"focus", app[@"t1"])] toMirror:f.mirror];
    assert([postedFor(field) isEqual:@[NSAccessibilityFocusedUIElementChangedNotification]]);
    assert(f.client.depth == 0);
    printf("  ok test_focus_coming_back_after_a_blur_nobody_took_is_told\n");
}

// Arrowing over the line break in "vo probe 123\nx" read "x", never "new line". VoiceOver reads the
// character at the caret by asking its range (AXRangeForIndex) and then its string; the line
// break is a character of its own, at the end of its line.
static void test_a_line_break_is_a_character_of_its_line(void) {
    NSMutableDictionary *composer = textField(@"c1", @"vo probe 123\nx");
    composer[@"role"] = NSAccessibilityTextAreaRole;
    composer[@"caret"] = @12;
    composer[@"states"] = @[@"editable", @"enabled", @"focusable", @"focused", @"multi line", @"showing"];
    buildApp(@[@"c1"], @[composer]);
    Fixture f = served();
    id field = firstChild(f.window);
    (void)[field accessibilityAttributeValue:NSAccessibilityValueAttribute];
    [f.client serve];
    NSString *forIndex = @"AXRangeForIndex", *style = @"AXStyleRangeForIndex";
    assert([[field accessibilityParameterizedAttributeNames] containsObject:forIndex]);
    assert([[field accessibilityParameterizedAttributeNames] containsObject:style]);
    NSRange at = [[field accessibilityAttributeValue:forIndex forParameter:@12] rangeValue];
    assert(NSEqualRanges(at, NSMakeRange(12, 1)));
    assert([[field accessibilityAttributeValue:NSAccessibilityStringForRangeParameterizedAttribute
                                  forParameter:[NSValue valueWithRange:at]] isEqual:@"\n"]);
    assert(NSEqualRanges([[field accessibilityAttributeValue:forIndex forParameter:@13] rangeValue], NSMakeRange(13, 1)));
    assert(NSEqualRanges([[field accessibilityAttributeValue:style forParameter:@12] rangeValue], NSMakeRange(0, 14)));
    // The break ends its line: line 0 is "vo probe 123\n", and the caret before it is on line 0.
    assert([[field accessibilityAttributeValue:NSAccessibilityLineForIndexParameterizedAttribute forParameter:@12] isEqual:@0]);
    assert(NSEqualRanges([[field accessibilityAttributeValue:NSAccessibilityRangeForLineParameterizedAttribute
                                                  forParameter:@0] rangeValue], NSMakeRange(0, 13)));
    assert(NSEqualRanges([[field accessibilityAttributeValue:NSAccessibilityRangeForLineParameterizedAttribute
                                                  forParameter:@1] rangeValue], NSMakeRange(13, 1)));
    assert([[field accessibilityAttributeValue:NSAccessibilityInsertionPointLineNumberAttribute] isEqual:@0]);
    assert(f.client.depth == 0);
    printf("  ok test_a_line_break_is_a_character_of_its_line\n");
}

// K3: still nothing read when arrowing over the break in the sixth run (VO's last phrase empty).
// 10.9's VoiceOver reads a character of a text area as an attributed string where the element
// lists AXAttributedStringForRange (as NSTextView and WebKit do), the character's range from
// AXRangeForIndex. Asked as VoiceOver asks: the break is "\n", a character of its own.
static void test_a_line_break_reads_as_voiceover_asks_for_it(void) {
    NSMutableDictionary *composer = textField(@"c1", @"vo probe 123\nx");
    composer[@"role"] = NSAccessibilityTextAreaRole;
    composer[@"caret"] = @13;
    composer[@"states"] = @[@"editable", @"enabled", @"focusable", @"focused", @"multi line", @"showing"];
    buildApp(@[@"c1"], @[composer]);
    Fixture f = served();
    id field = firstChild(f.window);
    (void)[field accessibilityAttributeValue:NSAccessibilityValueAttribute];
    [f.client serve];
    NSString *attributed = @"AXAttributedStringForRange";
    assert([[field accessibilityParameterizedAttributeNames] containsObject:attributed]);
    for (NSNumber *index in @[@11, @12, @13]) {   // "3", the break, "x"
        NSValue *range = [field accessibilityAttributeValue:@"AXRangeForIndex" forParameter:index];
        assert(NSEqualRanges(range.rangeValue, NSMakeRange(index.unsignedIntegerValue, 1)));
        NSString *plain = [field accessibilityAttributeValue:NSAccessibilityStringForRangeParameterizedAttribute
                                                forParameter:range];
        NSAttributedString *read = [field accessibilityAttributeValue:attributed forParameter:range];
        assert([read isKindOfClass:[NSAttributedString class]]);
        assert([read.string isEqualToString:plain]);
        assert([read.string isEqualToString:[@"vo probe 123\nx" substringWithRange:range.rangeValue]]);
    }
    // A whole line, as VoiceOver reads one: its text, break and all; a range past the end, clipped.
    NSAttributedString *line = [field accessibilityAttributeValue:attributed
                                                     forParameter:[NSValue valueWithRange:NSMakeRange(0, 13)]];
    assert([line.string isEqualToString:@"vo probe 123\n"]);
    assert([[[field accessibilityAttributeValue:attributed
                                   forParameter:[NSValue valueWithRange:NSMakeRange(13, 5)]] string] isEqualToString:@"x"]);
    assert(f.client.depth == 0);
    printf("  ok test_a_line_break_reads_as_voiceover_asks_for_it\n");
}

// A password's text is never read, attributed or not.
static void test_a_passwords_text_is_never_read_attributed(void) {
    NSMutableDictionary *secret = textField(@"pw", @"");
    [secret addEntriesFromDictionary:@{@"subrole": NSAccessibilitySecureTextFieldSubrole, @"value": [NSNull null],
                                       @"length": @8}];
    buildApp(@[@"pw"], @[secret]);
    Fixture f = served();
    id field = firstChild(f.window);
    [f.client serve];
    assert([field accessibilityAttributeValue:@"AXAttributedStringForRange"
                                 forParameter:[NSValue valueWithRange:NSMakeRange(0, 1)]] == nil);
    printf("  ok test_a_passwords_text_is_never_read_attributed\n");
}

// Qt marks an editable combo box editable, and its line edit, which takes the focus, too. The combo
// box has no text of its own: the line edit is the text field, and focus and typing on it are its
// own, never told on a combo box with nothing to say.
static void test_focus_on_a_qt_combo_box_line_edit_is_the_line_edits(void) {
    NSMutableDictionary *combo = textField(@"cb", @"");
    [combo addEntriesFromDictionary:@{@"value": [NSNull null], @"length": [NSNull null], @"caret": [NSNull null],
                                      @"atspi_role": @"combo box", @"children": @[@"le"],
                                      @"states": @[@"editable", @"enabled", @"showing"]}];
    NSMutableDictionary *line = atspi(textField(@"le", @"ab"), @"text", @[@"editable", @"enabled", @"focusable", @"showing"]);
    buildApp(@[@"cb"], @[combo, line]);
    Fixture f = served();
    NSView *view = viewOf(f.window);
    id box = firstChild(f.window);
    PortholeAccessibilityElement *part = [PortholeAccessibilityElement elementForRef:@"le" view:(id)view];
    assert(![part accessibilityIsIgnored]);
    [posted removeAllObjects];
    NSMutableDictionary *typed = [[line mutableCopy] autorelease];
    typed[@"states"] = @[@"editable", @"enabled", @"focusable", @"focused", @"showing"];
    [PortholeAccessibilityElement applyEvents:@[event(@"focus", typed)] toMirror:f.mirror];
    assert([view accessibilityFocusedUIElement] == part);
    assert([postedFor(part) containsObject:NSAccessibilityFocusedUIElementChangedNotification]);
    typed[@"value"] = @"abc";
    typed[@"length"] = @3;
    typed[@"caret"] = @3;
    [PortholeAccessibilityElement applyEvents:@[event(@"text", typed), event(@"caret", typed)] toMirror:f.mirror];
    assert([postedFor(part) containsObject:NSAccessibilityValueChangedNotification]);
    assert([postedFor(part) containsObject:NSAccessibilitySelectedTextChangedNotification]);
    assert([[part accessibilityAttributeValue:NSAccessibilityValueAttribute] isEqual:@"abc"]);
    assert(postedFor(box).count == 0);
    assert(f.client.depth == 0);
    printf("  ok test_focus_on_a_qt_combo_box_line_edit_is_the_line_edits\n");
}

// The other tests record posts before AppKit sees them. Live, 10.9's AppKit passes a change
// posted on an element that isn't a view (typing's AXValueChanged and AXSelectedTextChanged, a
// title or a layout change) on to readers only if the element says it supports notifications;
// focus and created go out regardless, which is why focus worked while typing said nothing.
static void test_appkit_passes_on_what_an_element_posts(void) {
    buildApp(@[@"t1"], @[textField(@"t1", @"hello")]);
    Fixture f = served();
    id field = firstChild(f.window);
    SEL gate = NSSelectorFromString(@"accessibilitySupportsNotifications");
    assert([field respondsToSelector:gate]);
    assert(((BOOL (*)(id, SEL))objc_msgSend)(field, gate));
    printf("  ok test_appkit_passes_on_what_an_element_posts\n");
}

static void test_popup_view_parents_to_owner_window(void) {
    // A menu's X window is matched to its AT-SPI menu only when the viewer says it is a popup.
    NSMutableDictionary *item = button(@"m1", @"Copy", @[@0, @0, @200, @20]);
    item[@"role"] = @"AXMenuItem";
    buildApp(@[@"m1"], @[item]);
    PortholeWindow *main = newWindow(NO);
    Fixture f = fixture(YES, ^NSDictionary *(NSDictionary *r) {
        return [r[@"op"] isEqual:@"window"] && ![r[@"popup"] isEqual:@YES] ? @{@"ref": [NSNull null]} : serve(r);
    });
    [f.client serve];
    PortholeWindow *popup = f.window;
    id m = firstChild(popup);
    assert([[m ref] isEqual:@"m1"]);
    // A menu item is named by its title, as a Mac menu item is, and can be pressed.
    assert([[m accessibilityAttributeValue:NSAccessibilityRoleAttribute] isEqual:NSAccessibilityMenuItemRole]);
    assert([[m accessibilityAttributeValue:NSAccessibilityTitleAttribute] isEqual:@"Copy"]);
    assert([[m accessibilityActionNames] isEqual:@[NSAccessibilityPressAction]]);
    for (NSDictionary *r in [f.client sentFor:@"window"]) assert([r[@"popup"] isEqual:@YES]);
    assert([[f.client sentFor:@"provisional"] count] == 0);   // menus have no saved structure

    // Its parents lead to its own (popup) window, not the main window.
    id up = m;
    NSWindow *last = nil;
    for (int i = 0; up && ![up isKindOfClass:[NSApplication class]] && i < 10; i++) {
        if ([up isKindOfClass:[NSWindow class]]) last = up;
        up = [up accessibilityAttributeValue:NSAccessibilityParentAttribute];
    }
    assert(last == popup.nativeWindow && last != main.nativeWindow);
    assert([m accessibilityAttributeValue:NSAccessibilityTopLevelUIElementAttribute] == popup.nativeWindow);
    assert([m accessibilityAttributeValue:NSAccessibilityWindowAttribute] == popup.nativeWindow);
    [popup.nativeWindow orderOut:nil];
    assert(f.client.depth == 0);
    printf("  ok test_popup_view_parents_to_owner_window\n");
}

// --- answering from the copy ---

// Every question a reader asks of a held element, through 10.9's API.
static void sweep(id element, NSUInteger depth) {
    for (NSString *name in [element accessibilityAttributeNames]) {
        (void)[element accessibilityAttributeValue:name];
        (void)[element accessibilityIsAttributeSettable:name];
    }
    (void)[element accessibilityParameterizedAttributeNames];
    (void)[element accessibilityActionNames];
    (void)[element accessibilityIsIgnored];
    if (depth > 8) return;
    for (id child in [element accessibilityAttributeValue:NSAccessibilityChildrenAttribute]) {
        assert([element accessibilityIndexOfChild:child] != NSNotFound);
        sweep(child, depth + 1);
    }
}

static void test_attribute_questions_never_send(void) {
    buildApp(@[@"g1", @"b1"], @[node(@"g1", @"AXGroup", @"Form", @[@0, @0, @400, @300], @[@"t1", @"p1"]),
                                textField(@"t1", @"hello"), password(), button(@"b1", @"OK", @[@500, @500, @80, @24])]);
    Fixture f = served();
    NSUInteger before = f.client.sent.count;
    NSView *view = viewOf(f.window);
    double start = cpuNow();
    for (int pass = 0; pass < 3; pass++) {
        sweep(view, 0);
        NSRect screen = screenFrameOf(view);
        for (CGFloat x = 5; x < 800; x += 50)
            for (CGFloat y = 5; y < 600; y += 50) (void)[view accessibilityHitTest:NSMakePoint(NSMinX(screen) + x, NSMaxY(screen) - y)];
        (void)[view accessibilityFocusedUIElement];
    }
    assert(cpuNow() - start < 0.5);
    assert(f.client.sent.count == before);
    assert(f.client.depth == 0);
    printf("  ok test_attribute_questions_never_send\n");
}

static void test_unheld_child_answers_group_then_posts_created(void) {
    buildApp(@[@"t1", @"b1"], @[textField(@"t1", @"hello"), button(@"b1", @"OK", @[@0, @0, @80, @24])]);
    __block int subtrees = 0;
    Fixture f = fixture(NO, ^NSDictionary *(NSDictionary *r) {
        if (![r[@"op"] isEqual:@"subtree"]) return serve(r);
        if (++subtrees > 1) return nil;   // the warm-up's continuation timed out
        NSMutableDictionary *w = [[recordOf(@"w") mutableCopy] autorelease], *t1 = [[recordOf(@"t1") mutableCopy] autorelease];
        w[@"parent"] = [NSNull null];
        t1[@"parent"] = @"w";
        return @{@"records": @[w, t1], @"truncated": @YES};   // b1 is listed, its record didn't come
    });
    [f.client serve];
    NSArray *children = [viewOf(f.window) accessibilityAttributeValue:NSAccessibilityChildrenAttribute];
    assert(children.count == 2);
    id b = children[1];
    assert([[b accessibilityAttributeValue:NSAccessibilityRoleAttribute] isEqual:NSAccessibilityGroupRole]);
    assert([b accessibilityAttributeValue:NSAccessibilityTitleAttribute] == nil);
    assert([[f.client.sent.lastObject objectForKey:@"op"] isEqual:@"element"]);   // fetched meanwhile
    assert(postedFor(b).count == 0);
    [f.client serve];
    assert([postedFor(b) containsObject:NSAccessibilityCreatedNotification]);
    assert([[b accessibilityAttributeValue:NSAccessibilityRoleAttribute] isEqual:NSAccessibilityButtonRole]);
    assert([[b accessibilityAttributeValue:NSAccessibilityTitleAttribute] isEqual:@"OK"]);
    printf("  ok test_unheld_child_answers_group_then_posts_created\n");
}

// Review5 I2: AppKit holds an element it was handed until it is told the element went. One handed
// out while it said nothing yet (unheld, a group), then held as a wrapper with nothing to say and
// so ignored, says it went when it goes: being ignored now doesn't mean it was never seen.
static void test_an_element_handed_out_then_ignored_still_says_it_went(void) {
    buildApp(@[@"t1", @"g1"], @[textField(@"t1", @"hello"),
                                node(@"g1", @"AXGroup", nil, @[@0, @100, @200, @50], @[@"b1"]),
                                button(@"b1", @"OK", @[@0, @100, @80, @24])]);
    __block int subtrees = 0;
    Fixture f = fixture(NO, ^NSDictionary *(NSDictionary *r) {
        if (![r[@"op"] isEqual:@"subtree"] || ++subtrees > 2) return serve(r);
        if (subtrees == 2) return nil;   // the warm-up's continuation timed out
        NSMutableDictionary *w = [[recordOf(@"w") mutableCopy] autorelease], *t1 = [[recordOf(@"t1") mutableCopy] autorelease];
        w[@"parent"] = [NSNull null];
        t1[@"parent"] = @"w";
        return @{@"records": @[w, t1], @"truncated": @YES};   // g1 is listed, its record didn't come
    });
    [f.client serve];
    NSView *view = viewOf(f.window);
    NSArray *children = [view accessibilityAttributeValue:NSAccessibilityChildrenAttribute];
    assert(children.count == 2);
    id g = children[1];   // handed out as a group
    assert([[g ref] isEqual:@"g1"] && ![g accessibilityIsIgnored]);
    assert([[g accessibilityAttributeValue:NSAccessibilityRoleAttribute] isEqual:NSAccessibilityGroupRole]);
    [f.client serve];   // its record comes: a wrapper with nothing to say
    (void)[view accessibilityAttributeValue:NSAccessibilityChildrenAttribute];
    [f.client serve];   // and what it holds
    children = [view accessibilityAttributeValue:NSAccessibilityChildrenAttribute];
    assert([g accessibilityIsIgnored]);
    assert(children.count == 2 && [[children[1] ref] isEqual:@"b1"]);
    [posted removeAllObjects];
    app[@"w"][@"children"] = @[@"t1"];   // it goes
    [PortholeAccessibilityElement applyEvents:@[@{@"event": @"children", @"ref": @"w"}] toMirror:f.mirror];
    [f.client serve];
    assert([postedFor(g) isEqual:@[NSAccessibilityUIElementDestroyedNotification]]);
    assert([postedFor(children[1]) isEqual:@[NSAccessibilityUIElementDestroyedNotification]]);
    printf("  ok test_an_element_handed_out_then_ignored_still_says_it_went\n");
}

// 10.9's VoiceOver takes an AXWebArea for WebKit's: it asks for AXLoaded, AXElementBusy and
// search predicates only WebKit answers, says "busy" and floods the element with questions.
static void test_no_element_is_a_web_area(void) {
    NSMutableDictionary *page = node(@"d1", @"AXWebArea", @"Signal", @[@0, @0, @800, @600], @[]);   // an older image's
    buildApp(@[@"d1"], @[page]);
    Fixture f = served();
    id doc = firstChild(f.window);
    assert([[doc accessibilityAttributeValue:NSAccessibilityRoleAttribute] isEqual:NSAccessibilityGroupRole]);
    assert([[doc accessibilityAttributeValue:NSAccessibilityDescriptionAttribute] isEqual:@"Signal"]);
    printf("  ok test_no_element_is_a_web_area\n");
}

// What a reader asks that an element doesn't answer is answered nil at once, from nothing held:
// never a fetch, nor a question about the window that would keep its frames refreshing.
static void test_unknown_questions_answer_nil_and_send_nothing(void) {
    buildApp(@[@"t1", @"b1"], @[textField(@"t1", @"hello"), button(@"b1", @"OK", @[@0, @0, @80, @24])]);
    __block int subtrees = 0;
    Fixture f = fixture(NO, ^NSDictionary *(NSDictionary *r) {
        if (![r[@"op"] isEqual:@"subtree"]) return serve(r);
        if (++subtrees > 1) return nil;
        NSMutableDictionary *w = [[recordOf(@"w") mutableCopy] autorelease], *t1 = [[recordOf(@"t1") mutableCopy] autorelease];
        w[@"parent"] = [NSNull null];
        t1[@"parent"] = @"w";
        return @{@"records": @[w, t1], @"truncated": @YES};   // b1 is listed, its record didn't come
    });
    [f.client serve];
    NSArray *children = [viewOf(f.window) accessibilityAttributeValue:NSAccessibilityChildrenAttribute];
    id field = children[0], unheld = children[1];
    fakeNow += 60;   // nobody has asked about the window lately
    [f.mirror tick];
    [f.client serve];
    NSUInteger before = f.client.sent.count;
    NSInteger questions = f.client.questions;
    NSArray *unknown = @[@"AXLoaded", @"AXElementBusy", @"AXLinkUIElements", @"AXARIALive", @"AXDOMIdentifier",
                         @"AXStartTextMarker", @"AXVisited", @"AXFocusableAncestor", @"AXNoSuchThing"];
    double start = cpuNow();
    for (int i = 0; i < 2000; i++)
        for (id element in @[field, unheld]) {
            for (NSString *a in unknown) assert([element accessibilityAttributeValue:a] == nil);
            assert([element accessibilityAttributeValue:@"AXUIElementsForSearchPredicate" forParameter:@{}] == nil);
            assert([element accessibilityAttributeValue:@"AXLengthForTextMarkerRange" forParameter:@0] == nil);
        }
    assert(cpuNow() - start < 0.5);
    assert(f.client.questions == questions);   // answered before anything is looked at, not even counted
    [f.mirror tick];
    assert(f.client.sent.count == before);
    assert(f.client.depth == 0);
    printf("  ok test_unknown_questions_answer_nil_and_send_nothing\n");
}

// --- Signal's shape, and what a VoiceOver move costs in it ---

// 10.9's AppKit hands a reader an element through this (AppKit exports it; no header declares it).
// For an element that doesn't say it notifies when destroyed, it names the element by its path of
// child indexes from the window, asking each ancestor its parent and its index of the child.
extern CFTypeRef NSAccessibilityCreateAXUIElementRef(id element);

static NSMutableDictionary *atspi(NSMutableDictionary *r, NSString *role, NSArray *states) {
    r[@"atspi_role"] = role;
    if (states) r[@"states"] = states;
    return r;
}

// Signal's window as AT-SPI showed it live: 18 unnamed wrappers (two with a named sibling), then a
// read-only grid whose only child is a "table row" holding the 18 chat rows; each row a cell, each
// cell a pressable button, each button an unnamed wrapper round its text. 25 levels. Every node
// carries Chromium's clickAncestor and showContextMenu actions, as live.
static void buildSignal(void) {
    NSMutableArray *records = [NSMutableArray array];
    NSArray *box = @[@0, @0, @800, @600];
    for (int i = 1; i <= 18; i++) {
        NSString *ref = [NSString stringWithFormat:@"p%d", i];
        NSString *next = i < 18 ? [NSString stringWithFormat:@"p%d", i + 1] : @"grid";
        NSMutableArray *kids = [NSMutableArray arrayWithObject:next];
        if (i == 5 || i == 12) {
            NSString *named = [NSString stringWithFormat:@"h%d", i];
            [kids addObject:named];
            [records addObject:atspi(node(named, @"AXStaticText", @"Signal", @[@0, @0, @80, @20], @[]), @"static", nil)];
        }
        [records addObject:atspi(node(ref, @"AXGroup", nil, box, kids), i % 2 ? @"panel" : @"section", nil)];
    }
    NSMutableArray *rows = [NSMutableArray array];
    for (int i = 1; i <= 18; i++) {
        NSString *row = [NSString stringWithFormat:@"r%d", i], *cell = [NSString stringWithFormat:@"c%d", i],
                 *b = [NSString stringWithFormat:@"b%d", i], *x = [NSString stringWithFormat:@"x%d", i],
                 *t = [NSString stringWithFormat:@"t%d", i], *name = [NSString stringWithFormat:@"Chat %d", i];
        NSArray *at = @[@0, @(60 * i), @300, @60];
        [rows addObject:row];
        [records addObject:atspi(node(row, @"AXRow", nil, at, @[cell]), @"table row", @[@"enabled", @"selectable", @"showing"])];
        [records addObject:atspi(node(cell, @"AXCell", nil, at, @[b]), @"table cell", @[@"read only", @"showing"])];
        NSMutableDictionary *pressable = atspi(button(b, name, at), @"button", @[@"enabled", @"focusable", @"sensitive", @"showing"]);
        pressable[@"actions"] = @[@"press"];
        pressable[@"children"] = @[x];
        [records addObject:pressable];
        [records addObject:atspi(node(x, @"AXGroup", nil, at, @[t]), @"panel", nil)];
        [records addObject:atspi(node(t, @"AXStaticText", name, at, @[]), @"static", nil)];
    }
    [records addObject:atspi(node(@"rg", @"AXRow", nil, @[@0, @60, @300, @1080], rows), @"table row", @[@"showing"])];
    [records addObject:atspi(node(@"grid", @"AXTable", @"Chats", @[@0, @60, @300, @540], @[@"rg"]), @"table",
                             @[@"focusable", @"read only", @"showing"])];
    // Chromium gives every node these two, whatever it is: neither makes a node worth showing.
    for (NSMutableDictionary *r in records)
        r[@"actions"] = [r[@"actions"] arrayByAddingObjectsFromArray:@[@"clickAncestor", @"showContextMenu"]];
    buildApp(@[@"p1"], records);
}

// VoiceOver's press on a Signal chat row never reached Linux. 10.9's AppKit names an element that
// doesn't say it notifies when destroyed by its path of child indexes from the window, asking every
// ancestor on the way (the walk that cost a move 3 s), and finds it again by that path when the
// press comes: Signal's lists change meanwhile, so the press lands on whatever holds that place
// now, or nothing. An element that says so is named by identity: no walk, and the press finds it.
static void test_appkit_names_an_element_by_identity_not_its_place(void) {
    buildSignal();
    Fixture f = served();
    NSView *view = viewOf(f.window);
    NSMutableDictionary *focus = [[app[@"b5"] mutableCopy] autorelease];
    focus[@"states"] = @[@"enabled", @"focusable", @"focused", @"sensitive", @"showing"];
    [PortholeAccessibilityElement applyEvents:@[event(@"focus", focus)] toMirror:f.mirror];
    id b5 = [view accessibilityFocusedUIElement];
    SEL byIdentity = NSSelectorFromString(@"accessibilityShouldUseUniqueId");   // AppKit's own question
    assert(((BOOL (*)(id, SEL))objc_msgSend)(b5, byIdentity));
    NSInteger before = f.client.questions;
    CFTypeRef named = NSAccessibilityCreateAXUIElementRef(b5);
    assert(named);
    CFRelease(named);
    assert(f.client.questions == before);   // nothing asked of its ancestors
    // The rows above it are reordered: the element VoiceOver holds is still the one it presses.
    NSMutableArray *rows = [[[app[@"rg"][@"children"] reverseObjectEnumerator] allObjects] mutableCopy];
    app[@"rg"][@"children"] = [rows autorelease];
    [PortholeAccessibilityElement applyEvents:@[@{@"event": @"children", @"ref": @"rg"}] toMirror:f.mirror];
    [f.client serve];
    [b5 accessibilityPerformAction:NSAccessibilityPressAction];
    assert([f.client.sent.lastObject isEqual:(@{@"op": @"press", @"ref": @"b5"})]);
    // Named by identity, an element says when it goes: so does each of a view that is forgotten.
    [posted removeAllObjects];
    [PortholeAccessibilityElement forgetView:(NSView<PortholeAccessibilityHost> *)view];
    assert([postedFor(b5) isEqual:@[NSAccessibilityUIElementDestroyedNotification]]);
    assert(f.client.depth == 0);
    printf("  ok test_appkit_names_an_element_by_identity_not_its_place\n");
}

// What VoiceOver asks on one move: the focused element, then up its parents to the window, at each
// level its siblings' role, title and position. Each question about an element is one AppKit
// request that first names the element (NSAccessibilityCreateAXUIElementRef), as AppKit does.
static id askAs10_9(id element, NSString *attribute) {
    CFTypeRef ref = NSAccessibilityCreateAXUIElementRef(element);
    if (ref) CFRelease(ref);
    return [element accessibilityAttributeValue:attribute];
}

static NSUInteger voiceOverMove(NSView *view, id focused) {
    NSUInteger levels = 0;
    for (NSString *a in @[NSAccessibilityRoleAttribute, NSAccessibilityTitleAttribute, NSAccessibilityDescriptionAttribute,
                          NSAccessibilityPositionAttribute, NSAccessibilitySizeAttribute])
        (void)askAs10_9(focused, a);
    for (id e = focused; e && e != view && levels < 64; levels++) {
        id parent = askAs10_9(e, NSAccessibilityParentAttribute);
        for (id sibling in askAs10_9(parent, NSAccessibilityChildrenAttribute) ?: @[])
            for (NSString *a in @[NSAccessibilityRoleAttribute, NSAccessibilityTitleAttribute, NSAccessibilityPositionAttribute])
                (void)askAs10_9(sibling, a);
        e = parent;
    }
    return levels;
}

// A VoiceOver move in Signal cost about 450k questions and 3 s of the main thread, AppKit walking
// parent chains 20-26 deep. Here it costs a bounded handful, and the pointless wrappers are gone.
static void test_a_voiceover_move_in_signal_is_cheap(void) {
    buildSignal();
    Fixture f = served();
    NSView *view = viewOf(f.window);
    NSMutableDictionary *focus = [[app[@"b5"] mutableCopy] autorelease];
    focus[@"states"] = @[@"enabled", @"focusable", @"focused", @"sensitive", @"showing"];
    [PortholeAccessibilityElement applyEvents:@[event(@"focus", focus)] toMirror:f.mirror];
    id focused = [view accessibilityFocusedUIElement];
    assert([[focused ref] isEqual:@"b5"]);
    (void)voiceOverMove(view, focused);   // the first move makes the elements
    NSInteger before = f.client.questions;
    double start = cpuNow();
    NSUInteger levels = voiceOverMove(view, focused);
    double took = cpuNow() - start;
    NSInteger questions = f.client.questions - before;
    fprintf(stderr, "  a VoiceOver move in Signal: %lu levels, %ld questions, %.1f ms\n",
            (unsigned long)levels, (long)questions, took * 1000);
    assert(levels <= 6);        // at a0d6f55: 23 levels, 7977 questions, 30.7 ms
    assert(questions <= 150);   // named by identity: 23 levels, 177 questions, 0.9 ms; wrappers ignored: 5, 87, 0.4
    assert(took < 0.010);
    assert(f.client.depth == 0);
    printf("  ok test_a_voiceover_move_in_signal_is_cheap\n");
}

// VoiceOver's mouse in Signal found the window's root at every point. Electron lays an empty panel
// over its whole page, after it, so drawn on top: the copy's hit went into it and stopped there,
// an ignored wrapper whose unignored ancestor is the window. And a web page's wrappers needn't
// hold what they wrap (a collapsed or absolutely positioned box). A hit is the topmost element
// that says something under the point: a chat row's text, its button where the text says nothing.
static void test_a_hit_in_signal_lands_on_what_is_under_the_point(void) {
    buildSignal();
    app[@"ov"] = atspi(node(@"ov", @"AXGroup", nil, @[@0, @0, @800, @600], @[]), @"panel", nil);
    app[@"p1"][@"children"] = @[@"p2", @"ov"];
    app[@"p10"][@"extents"] = @[@0, @0, @800, @0];   // collapsed: its contents overflow it
    Fixture f = served();
    NSView *view = viewOf(f.window);
    NSRect screen = screenFrameOf(view);
    // Chat 3's row is at root (0, 180, 300, 60).
    id hit = [view accessibilityHitTest:NSMakePoint(NSMinX(screen) + 150, NSMaxY(screen) - 210)];
    assert([hit isKindOfClass:[PortholeAccessibilityElement class]]);
    assert([[hit ref] isEqual:@"t3"] || [[hit ref] isEqual:@"b3"]);
    assert([[f.client sentFor:@"hit"] count] == 0);   // answered from the copy
    // Where the copy has nothing to say under the point, the app is asked, and its answer is the
    // hit once it comes: here a button the copy's frames don't place there.
    serviceHit = @"b7";
    NSPoint empty = NSMakePoint(NSMinX(screen) + 600, NSMaxY(screen) - 300);
    assert([view accessibilityHitTest:empty] == view);
    assert([[f.client sentFor:@"hit"] count] == 1);
    assert([[f.client sentFor:@"hit"][0][@"xid"] isEqual:@(Xid)]);
    [f.client serve];
    hit = [view accessibilityHitTest:empty];
    assert([hit isKindOfClass:[PortholeAccessibilityElement class]] && [[hit ref] isEqual:@"b7"]);
    assert([[f.client sentFor:@"hit"] count] == 1);
    serviceHit = nil;
    assert(f.client.depth == 0);
    printf("  ok test_a_hit_in_signal_lands_on_what_is_under_the_point\n");
}

// A group with nothing to say (no name, no description, no label, no focus, no actions, no text,
// not a row or table or list) is ignored the AppKit way: its parent answers its children as its
// own, its children answer their nearest unignored ancestor as their parent, a hit test and the
// focus skip it, and what is posted about it goes to that ancestor.
static void test_pointless_wrappers_are_ignored_the_appkit_way(void) {
    NSArray *box = @[@0, @0, @800, @600], *small = @[@500, @500, @20, @20];
    NSMutableDictionary *focusable = node(@"f1", @"AXGroup", nil, small, @[]);
    focusable[@"states"] = @[@"enabled", @"focusable", @"showing"];
    NSMutableDictionary *acting = node(@"a1", @"AXGroup", nil, small, @[]);
    acting[@"actions"] = @[@"click"];
    NSMutableDictionary *described = node(@"d1", @"AXGroup", nil, small, @[]);
    described[@"description"] = @"Card";
    NSMutableDictionary *text = node(@"x1", @"AXGroup", nil, small, @[]);
    text[@"length"] = @3;
    NSMutableDictionary *list = atspi(node(@"l1", @"AXGroup", nil, small, @[]), @"list", nil);
    buildApp(@[@"p1"], @[node(@"p1", @"AXGroup", nil, box, @[@"p2"]),
                         node(@"p2", @"AXGroup", @"", box, @[@"b1", @"n1", @"e1", @"p3", @"f1", @"a1", @"d1", @"x1", @"l1"]),
                         button(@"b1", @"OK", @[@10, @10, @80, @24]), node(@"n1", @"AXGroup", @"Card", small, @[]),
                         node(@"e1", @"AXGroup", nil, small, @[]), node(@"p3", @"AXGroup", nil, box, @[@"t1"]),
                         textField(@"t1", @"hello"), focusable, acting, described, text, list]);
    Fixture f = served();
    NSView *view = viewOf(f.window);
    NSArray *kids = [view accessibilityAttributeValue:NSAccessibilityChildrenAttribute];
    NSMutableArray *refs = [NSMutableArray array];
    for (id kid in kids) [refs addObject:[kid ref]];
    assert([refs isEqual:(@[@"b1", @"n1", @"t1", @"f1", @"a1", @"d1", @"x1", @"l1"])]);
    PortholeAccessibilityElement *p2 = [PortholeAccessibilityElement elementForRef:@"p2" view:(id)view];
    assert([p2 accessibilityIsIgnored]);
    assert([[PortholeAccessibilityElement elementForRef:@"e1" view:(id)view] accessibilityIsIgnored]);
    for (id kid in kids) {
        assert(![kid accessibilityIsIgnored]);
        assert([kid accessibilityAttributeValue:NSAccessibilityParentAttribute] == view);
        assert([view accessibilityIndexOfChild:kid] == [kids indexOfObjectIdenticalTo:kid]);
    }
    // A hit on nothing but wrappers is the window; on the field, the field.
    NSRect screen = screenFrameOf(view);
    assert([view accessibilityHitTest:NSMakePoint(NSMinX(screen) + 700, NSMaxY(screen) - 300)] == view);
    assert([view accessibilityHitTest:NSMakePoint(NSMinX(screen) + 15, NSMaxY(screen) - 25)] == kids[2]);
    // What changes in a wrapper is posted on the window, which answers for it.
    [posted removeAllObjects];
    app[@"p2"][@"children"] = @[@"b1", @"n1"];
    [PortholeAccessibilityElement applyEvents:@[@{@"event": @"children", @"ref": @"p2"}] toMirror:f.mirror];
    [f.client serve];
    assert(postedFor(p2).count == 0);
    assert([postedFor(view) containsObject:NSAccessibilityLayoutChangedNotification]);
    kids = [view accessibilityAttributeValue:NSAccessibilityChildrenAttribute];
    assert(kids.count == 2 && [[kids[1] ref] isEqual:@"n1"]);
    // A wrapper that comes to say something stops being ignored.
    app[@"p2"][@"label"] = @"Chats";
    [PortholeAccessibilityElement applyEvents:@[event(@"name", app[@"p2"])] toMirror:f.mirror];
    assert(![p2 accessibilityIsIgnored]);
    kids = [view accessibilityAttributeValue:NSAccessibilityChildrenAttribute];
    assert(kids.count == 1 && kids[0] == p2);
    assert(f.client.depth == 0);

    // One the app comes to make focusable stops being ignored, though nothing it says changed.
    buildApp(@[@"q1"], @[node(@"q1", @"AXGroup", nil, box, @[@"b1"]), button(@"b1", @"OK", @[@10, @10, @80, @24])]);
    f = served();
    view = viewOf(f.window);
    kids = [view accessibilityAttributeValue:NSAccessibilityChildrenAttribute];
    assert(kids.count == 1 && [[kids[0] ref] isEqual:@"b1"]);
    app[@"q1"][@"states"] = @[@"enabled", @"focusable", @"showing"];
    [PortholeAccessibilityElement applyEvents:@[@{@"event": @"children", @"ref": @"w"}] toMirror:f.mirror];
    [f.client serve];
    kids = [view accessibilityAttributeValue:NSAccessibilityChildrenAttribute];
    assert(kids.count == 1 && [[kids[0] ref] isEqual:@"q1"]);
    printf("  ok test_pointless_wrappers_are_ignored_the_appkit_way\n");
}

// Each element keeps its children and their places until the copy says its list changed: asking a
// child's index is a lookup, not a walk. Attribute names are one constant list per role.
static void test_children_and_their_places_are_kept(void) {
    NSMutableArray *refs = [NSMutableArray array], *records = [NSMutableArray array];
    for (int i = 0; i < 2000; i++) {
        NSString *ref = [NSString stringWithFormat:@"b%d", i];
        [refs addObject:ref];
        [records addObject:button(ref, ref, @[@0, @0, @10, @10])];
    }
    buildApp(@[@"g1"], [records arrayByAddingObject:node(@"g1", @"AXGroup", @"Many", @[@0, @0, @800, @600], refs)]);
    Fixture f = served();
    id group = firstChild(f.window);
    NSArray *kids = [group accessibilityAttributeValue:NSAccessibilityChildrenAttribute];
    assert(kids.count == 2000);
    assert([group accessibilityAttributeValue:NSAccessibilityChildrenAttribute] == kids);   // kept
    double start = cpuNow();
    for (NSUInteger i = 0; i < kids.count; i++) assert([group accessibilityIndexOfChild:kids[i]] == i);
    assert(cpuNow() - start < 0.020);
    assert([kids[0] accessibilityAttributeNames] == [kids[1] accessibilityAttributeNames]);
    // The list changes: asked again, it is the new one.
    app[@"g1"][@"children"] = [refs subarrayWithRange:NSMakeRange(1000, 1000)];
    [PortholeAccessibilityElement applyEvents:@[@{@"event": @"children", @"ref": @"g1"}] toMirror:f.mirror];
    [f.client serve];
    NSArray *now = [group accessibilityAttributeValue:NSAccessibilityChildrenAttribute];
    assert(now.count == 1000 && [[now[0] ref] isEqual:@"b1000"]);
    assert([group accessibilityIndexOfChild:kids[0]] == NSNotFound);
    assert([group accessibilityIndexOfChild:now[5]] == 5);
    assert(f.client.depth == 0);
    printf("  ok test_children_and_their_places_are_kept\n");
}

// Every element says what it is in words, as AppKit's own say it: a reader never speaks a raw role.
static void test_every_element_has_a_role_description(void) {
    NSArray *roles = @[@[@"AXGroup"], @[@"AXRow"], @[@"AXButton"], @[@"AXTextField"], @[@"AXTextArea"],
                       @[@"AXStaticText"], @[@"AXMenuItem"], @[@"AXMenu"], @[@"AXMenuBar"], @[@"AXTabGroup"],
                       @[@"AXScrollArea"], @[@"AXOutline"], @[@"AXCell"], @[@"AXTable"], @[@"AXList"], @[@"AXImage"],
                       @[@"AXLink"], @[@"AXSlider"], @[@"AXPopUpButton"], @[@"AXCheckBox"], @[@"AXRadioButton"],
                       @[@"AXRadioButton", @"AXTabButton"], @[@"AXTextField", @"AXSecureTextField"],
                       @[@"AXWebArea"], @[@"AXSomethingNew"]];
    NSMutableArray *top = [NSMutableArray array], *records = [NSMutableArray array];
    for (NSUInteger i = 0; i < roles.count; i++) {
        NSString *ref = [NSString stringWithFormat:@"e%lu", (unsigned long)i];
        NSMutableDictionary *r = node(ref, roles[i][0], ref, @[@0, @0, @10, @10], @[]);   // named: none passed over
        if ([roles[i] count] > 1) r[@"subrole"] = roles[i][1];
        [top addObject:ref];
        [records addObject:r];
    }
    buildApp(top, records);
    Fixture f = served();
    NSArray *children = [viewOf(f.window) accessibilityAttributeValue:NSAccessibilityChildrenAttribute];
    assert(children.count == roles.count);
    for (NSUInteger i = 0; i < roles.count; i++) {
        id e = children[i];
        NSString *role = [e accessibilityAttributeValue:NSAccessibilityRoleAttribute];
        NSString *subrole = [e accessibilityAttributeValue:NSAccessibilitySubroleAttribute];
        NSString *said = [e accessibilityAttributeValue:NSAccessibilityRoleDescriptionAttribute];
        NSString *appkit = NSAccessibilityRoleDescription(role, subrole);
        if (!said.length || [said hasPrefix:@"AX"] || (appkit.length && ![appkit hasPrefix:@"AX"] && ![said isEqual:appkit])) {
            fprintf(stderr, "%s/%s said \"%s\" (AppKit: \"%s\")\n", [role UTF8String], [subrole UTF8String] ?: "",
                    [said UTF8String] ?: "(nil)", [appkit UTF8String] ?: "(nil)");
            assert(!"a role description a reader can speak");
        }
        assert([[e accessibilityAttributeNames] containsObject:NSAccessibilityRoleDescriptionAttribute]);
    }
    assert(f.client.depth == 0);
    printf("  ok test_every_element_has_a_role_description\n");
}

// A landmark (Signal's conversation list, its open chat) holds nothing a group would be kept for,
// yet it is what VoiceOver's Landmarks rotor lists: kept, and said as WebKit on 10.9 says it. One of
// no kind 10.9 knows stays a group that holds nothing, passed over.
static void test_a_landmark_is_kept_and_said_as_webkit_says_it(void) {
    NSArray *kinds = @[@[@"AXLandmarkMain", @"main"], @[@"AXLandmarkNavigation", @"navigation"],
                       @[@"AXLandmarkBanner", @"banner"], @[@"AXLandmarkComplementary", @"complementary"],
                       @[@"AXLandmarkContentInfo", @"content information"], @[@"AXLandmarkSearch", @"search"],
                       @[@"AXLandmarkApplication", @"application"]];
    NSMutableArray *top = [NSMutableArray array], *records = [NSMutableArray array];
    for (NSUInteger i = 0; i <= kinds.count; i++) {
        NSString *ref = [NSString stringWithFormat:@"m%lu", (unsigned long)i], *kid = [ref stringByAppendingString:@"b"];
        NSMutableDictionary *r = atspi(node(ref, @"AXGroup", nil, @[@0, @0, @10, @10], @[kid]), @"landmark",
                                       @[@"enabled", @"sensitive", @"showing"]);
        if (i < kinds.count) r[@"subrole"] = kinds[i][0];
        r[@"actions"] = @[@"clickAncestor", @"showContextMenu"];
        [top addObject:ref];
        [records addObject:r];
        [records addObject:node(kid, @"AXButton", @"Go", @[@0, @0, @10, @10], @[])];
    }
    buildApp(top, records);
    Fixture f = served();
    NSView *view = viewOf(f.window);
    for (NSUInteger i = 0; i <= kinds.count; i++) {
        PortholeAccessibilityElement *e = [PortholeAccessibilityElement elementForRef:[NSString stringWithFormat:@"m%lu", (unsigned long)i] view:(id)view];
        if (i == kinds.count) { assert([e accessibilityIsIgnored]); continue; }
        assert(![e accessibilityIsIgnored]);
        assert([[e accessibilityAttributeValue:NSAccessibilitySubroleAttribute] isEqual:kinds[i][0]]);
        NSString *said = [e accessibilityAttributeValue:NSAccessibilityRoleDescriptionAttribute];
        if (![said isEqual:kinds[i][1]]) { fprintf(stderr, "%s said \"%s\"\n", [kinds[i][0] UTF8String], [said UTF8String]); assert(!"WebKit's words"); }
    }
    assert(f.client.depth == 0);
    printf("  ok test_a_landmark_is_kept_and_said_as_webkit_says_it\n");
}

static NSArray *elementsOf(id element, NSString *attribute) {
    id value = [element accessibilityAttributeValue:attribute];
    assert([value isKindOfClass:[NSArray class]]);
    return value;
}

// A table or list says which of its children are rows, which show and which are selected, and each
// row where it is; VoiceOver reads a table without them as empty.
static void test_tables_and_lists_answer_their_rows(void) {
    NSMutableDictionary *table = node(@"tb", @"AXTable", @"Chats", @[@0, @0, @400, @100], @[@"hd", @"r0", @"r1", @"r2"]);
    NSMutableDictionary *header = node(@"hd", @"AXGroup", @"Header", @[@0, @0, @400, @10], @[]);
    NSMutableDictionary *r0 = node(@"r0", @"AXRow", @"Alice", @[@0, @10, @400, @40], @[]);
    NSMutableDictionary *r1 = node(@"r1", @"AXRow", @"Bob", @[@0, @50, @400, @40], @[]);
    r1[@"states"] = @[@"enabled", @"selected", @"showing"];
    NSMutableDictionary *r2 = node(@"r2", @"AXRow", @"Carol", @[@0, @200, @400, @40], @[]);   // scrolled out of the table
    NSMutableDictionary *list = node(@"ls", @"AXList", @"Contacts", @[@0, @300, @400, @100], @[@"l0"]);
    NSMutableDictionary *l0 = node(@"l0", @"AXRow", @"Dave", @[@0, @300, @400, @40], @[]);
    NSMutableDictionary *outline = node(@"ol", @"AXOutline", @"Folders", @[@400, @0, @200, @100], @[@"o0"]);
    NSMutableDictionary *o0 = node(@"o0", @"AXRow", @"Inbox", @[@400, @0, @200, @20], @[]);
    buildApp(@[@"tb", @"ls", @"ol"], @[table, header, r0, r1, r2, list, l0, outline, o0]);
    Fixture f = served();
    NSArray *children = [viewOf(f.window) accessibilityAttributeValue:NSAccessibilityChildrenAttribute];
    id tb = children[0], ls = children[1], ol = children[2];
    NSArray *tableKids = [tb accessibilityAttributeValue:NSAccessibilityChildrenAttribute];
    id e0 = tableKids[1], e1 = tableKids[2], e2 = tableKids[3];
    for (NSString *a in @[NSAccessibilityRowsAttribute, NSAccessibilityVisibleRowsAttribute, NSAccessibilityColumnsAttribute,
                          NSAccessibilitySelectedRowsAttribute]) {
        assert([[tb accessibilityAttributeNames] containsObject:a]);
        assert([[ls accessibilityAttributeNames] containsObject:a]);
        assert([[ol accessibilityAttributeNames] containsObject:a]);
        assert(![[e0 accessibilityAttributeNames] containsObject:a]);
    }
    assert([elementsOf(tb, NSAccessibilityRowsAttribute) isEqual:(@[e0, e1, e2])]);
    assert([elementsOf(tb, NSAccessibilityVisibleRowsAttribute) isEqual:(@[e0, e1])]);
    assert([elementsOf(tb, NSAccessibilitySelectedRowsAttribute) isEqual:@[e1]]);
    assert([elementsOf(tb, NSAccessibilityColumnsAttribute) isEqual:@[]]);
    NSArray *listRows = elementsOf(ls, NSAccessibilityRowsAttribute);
    assert(listRows.count == 1 && [[listRows[0] accessibilityAttributeValue:NSAccessibilityTitleAttribute] ?: [listRows[0] accessibilityAttributeValue:NSAccessibilityDescriptionAttribute] isEqual:@"Dave"]);
    assert(elementsOf(ol, NSAccessibilityRowsAttribute).count == 1);
    assert([elementsOf(ls, NSAccessibilitySelectedRowsAttribute) isEqual:@[]]);
    // A list also answers 10.9's list attributes, which VoiceOver walks a list by.
    for (NSString *a in @[NSAccessibilityVisibleChildrenAttribute, NSAccessibilitySelectedChildrenAttribute])
        assert([[ls accessibilityAttributeNames] containsObject:a]);
    assert([elementsOf(ls, NSAccessibilityVisibleChildrenAttribute) isEqual:listRows]);
    assert([elementsOf(ls, NSAccessibilitySelectedChildrenAttribute) isEqual:@[]]);

    // Each row says where it is among its table's rows.
    assert([[e0 accessibilityAttributeNames] containsObject:NSAccessibilityIndexAttribute]);
    assert([[e0 accessibilityAttributeValue:NSAccessibilityIndexAttribute] isEqual:@0]);
    assert([[e2 accessibilityAttributeValue:NSAccessibilityIndexAttribute] isEqual:@2]);
    assert([[listRows[0] accessibilityAttributeValue:NSAccessibilityIndexAttribute] isEqual:@0]);
    assert(![[tb accessibilityAttributeNames] containsObject:NSAccessibilityIndexAttribute]);
    assert([[e1 accessibilityAttributeValue:NSAccessibilitySelectedAttribute] boolValue]);
    assert(f.client.depth == 0);
    printf("  ok test_tables_and_lists_answer_their_rows\n");
}

// Signal's grid: its only child is an AT-SPI "table row" acting as a row group, holding the rows.
// That wrapper is a group, passed over and not a row; the grid's rows are gathered through it, and
// each row's index is its place among them, looked up rather than counted.
// Signal's chat list said "No selection" with a chat open. Chromium says a grid row's
// aria-selected on whatever carries it: the row, its cell, or the button in the cell. A row is
// selected where it, or what it holds within three levels, says selected or checked.
static void test_a_row_is_selected_by_what_it_holds(void) {
    buildSignal();
    app[@"b3"][@"states"] = @[@"enabled", @"focusable", @"selected", @"sensitive", @"showing"];
    app[@"c5"][@"states"] = @[@"read only", @"checked", @"showing"];
    Fixture f = served();
    NSView *view = viewOf(f.window);
    id grid = firstChild(f.window);
    NSArray *selected = elementsOf(grid, NSAccessibilitySelectedRowsAttribute);
    assert(selected.count == 2 && [[selected[0] ref] isEqual:@"r3"] && [[selected[1] ref] isEqual:@"r5"]);
    PortholeAccessibilityElement *row = [PortholeAccessibilityElement elementForRef:@"r3" view:(id)view];
    assert([[row accessibilityAttributeValue:NSAccessibilitySelectedAttribute] boolValue]);
    row = [PortholeAccessibilityElement elementForRef:@"r4" view:(id)view];
    assert(![[row accessibilityAttributeValue:NSAccessibilitySelectedAttribute] boolValue]);
    // Opening another chat moves it, and the table says its selection changed.
    [posted removeAllObjects];
    app[@"b3"][@"states"] = @[@"enabled", @"focusable", @"sensitive", @"showing"];
    [PortholeAccessibilityElement applyEvents:@[@{@"event": @"state", @"ref": @"b3", @"state": @"selected", @"on": @NO}]
                                     toMirror:f.mirror];
    [f.client serve];
    selected = elementsOf(grid, NSAccessibilitySelectedRowsAttribute);
    assert(selected.count == 1 && [[selected[0] ref] isEqual:@"r5"]);
    assert([postedFor(grid) containsObject:NSAccessibilitySelectedRowsChangedNotification]);
    assert(f.client.depth == 0);
    printf("  ok test_a_row_is_selected_by_what_it_holds\n");
}

static void test_rows_under_a_row_group_are_the_table_rows(void) {
    buildSignal();
    Fixture f = served();
    NSView *view = viewOf(f.window);
    id grid = firstChild(f.window);
    assert([[grid ref] isEqual:@"grid"]);
    PortholeAccessibilityElement *group = [PortholeAccessibilityElement elementForRef:@"rg" view:(id)view];
    assert([[group accessibilityAttributeValue:NSAccessibilityRoleAttribute] isEqual:NSAccessibilityGroupRole]);
    assert([group accessibilityIsIgnored]);
    NSArray *rows = elementsOf(grid, NSAccessibilityRowsAttribute);
    assert(rows.count == 18 && [[rows[4] ref] isEqual:@"r5"]);
    assert([elementsOf(grid, NSAccessibilityChildrenAttribute) isEqual:rows]);
    assert([rows[4] accessibilityAttributeValue:NSAccessibilityParentAttribute] == grid);
    assert([[rows[4] accessibilityAttributeValue:NSAccessibilityIndexAttribute] isEqual:@4]);
    assert(elementsOf(grid, NSAccessibilityVisibleRowsAttribute).count == 9);   // those inside the grid's frame
    // ...and through up to three wrappers.
    app[@"grid"][@"children"] = @[@"m1"];
    app[@"m1"] = node(@"m1", @"AXGroup", nil, @[@0, @60, @300, @540], @[@"m2"]);
    app[@"m2"] = node(@"m2", @"AXGroup", nil, @[@0, @60, @300, @540], @[@"m3"]);
    app[@"m3"] = node(@"m3", @"AXGroup", nil, @[@0, @60, @300, @540], app[@"rg"][@"children"]);
    [PortholeAccessibilityElement applyEvents:@[@{@"event": @"children", @"ref": @"grid"}] toMirror:f.mirror];
    [f.client serve];
    assert(elementsOf(grid, NSAccessibilityRowsAttribute).count == 18);
    assert([[elementsOf(grid, NSAccessibilityRowsAttribute)[17] accessibilityAttributeValue:NSAccessibilityIndexAttribute] isEqual:@17]);

    // A long list's rows each say their index at the cost of a lookup.
    NSMutableArray *refs = [NSMutableArray array], *records = [NSMutableArray array];
    for (int i = 0; i < 2000; i++) {
        NSString *ref = [NSString stringWithFormat:@"r%d", i];
        [refs addObject:ref];
        [records addObject:node(ref, @"AXRow", ref, @[@0, @(10 * i), @400, @10], @[])];
    }
    buildApp(@[@"ls"], [records arrayByAddingObject:node(@"ls", @"AXList", @"Files", @[@0, @0, @400, @600], refs)]);
    f = served();
    rows = elementsOf(firstChild(f.window), NSAccessibilityRowsAttribute);
    assert(rows.count == 2000);
    // Review5 M6: timed on this thread's CPU, not the wall clock, which under ctest -j4 counted the
    // other tests' time too (the 50 ms bound aborted). The work is held to what was held: no send.
    NSUInteger sends = f.client.sent.count;
    double start = cpuNow();
    for (NSUInteger i = 0; i < rows.count; i++)
        assert([[rows[i] accessibilityAttributeValue:NSAccessibilityIndexAttribute] unsignedIntegerValue] == i);
    assert(cpuNow() - start < 0.100);   // about 9 ms here
    assert(f.client.sent.count == sends);
    assert(f.client.depth == 0);
    printf("  ok test_rows_under_a_row_group_are_the_table_rows\n");
}

// A list item is a row of its list, which the service knows only when it read the list in the same
// walk. A record that comes without it (a focus event, an element fetch, a walk rooted at the item)
// says group: the row the copy holds stays a row, by the list it holds above it. And a list item is
// never passed over, even one that isn't a row.
static void test_a_list_item_stays_its_lists_row(void) {
    NSMutableDictionary *list = atspi(node(@"ls", @"AXList", @"Chats", @[@0, @0, @400, @300], @[@"i1", @"i2", @"i3"]), @"list box", nil);
    NSMutableArray *records = [NSMutableArray arrayWithObject:list];
    for (int i = 1; i <= 3; i++) {
        NSString *ref = [NSString stringWithFormat:@"i%d", i];
        [records addObject:atspi(node(ref, @"AXRow", nil, @[@0, @(40 * i), @400, @40], @[]), @"list item",
                                 @[@"enabled", @"focusable", @"selectable", @"showing"])];
    }
    [records addObject:atspi(node(@"g1", @"AXGroup", nil, @[@0, @300, @400, @40], @[@"i9"]), @"panel", nil)];
    [records addObject:atspi(node(@"i9", @"AXGroup", nil, @[@0, @300, @400, @40], @[]), @"list item", nil)];
    buildApp(@[@"ls", @"g1"], records);
    Fixture f = served();
    NSView *view = viewOf(f.window);
    id ls = firstChild(f.window);
    assert(elementsOf(ls, NSAccessibilityRowsAttribute).count == 3);
    PortholeAccessibilityElement *i2 = [PortholeAccessibilityElement elementForRef:@"i2" view:(id)view];
    // Focus moves to a row; the service, not knowing its list, says group.
    NSMutableDictionary *focus = [[app[@"i2"] mutableCopy] autorelease];
    focus[@"role"] = NSAccessibilityGroupRole;
    focus[@"states"] = @[@"enabled", @"focusable", @"focused", @"selectable", @"showing"];
    [PortholeAccessibilityElement applyEvents:@[event(@"focus", focus)] toMirror:f.mirror];
    assert([[i2 accessibilityAttributeValue:NSAccessibilityRoleAttribute] isEqual:NSAccessibilityRowRole]);
    assert(elementsOf(ls, NSAccessibilityRowsAttribute).count == 3);
    assert([[i2 accessibilityAttributeValue:NSAccessibilityIndexAttribute] isEqual:@1]);
    // A walk rooted at the item (its children changed) says group too.
    app[@"i3"][@"role"] = NSAccessibilityGroupRole;
    [PortholeAccessibilityElement applyEvents:@[@{@"event": @"children", @"ref": @"i3"}] toMirror:f.mirror];
    [f.client serve];
    PortholeAccessibilityElement *i3 = [PortholeAccessibilityElement elementForRef:@"i3" view:(id)view];
    assert([[i3 accessibilityAttributeValue:NSAccessibilityRoleAttribute] isEqual:NSAccessibilityRowRole]);
    assert([[i3 accessibilityAttributeValue:NSAccessibilityIndexAttribute] isEqual:@2]);
    // Outside a list, an unnamed list item is a group, and still shown.
    PortholeAccessibilityElement *i9 = [PortholeAccessibilityElement elementForRef:@"i9" view:(id)view];
    assert([[i9 accessibilityAttributeValue:NSAccessibilityRoleAttribute] isEqual:NSAccessibilityGroupRole]);
    assert(![i9 accessibilityIsIgnored]);
    assert(f.client.depth == 0);
    printf("  ok test_a_list_item_stays_its_lists_row\n");
}

// A tree is an outline only when it has rows. GTK's tree views give their cells as the tree's own
// children: that one stays a group whose cells a reader walks, as it was, not an empty outline.
static void test_a_tree_without_rows_stays_a_group_of_cells(void) {
    NSArray *at = @[@0, @0, @200, @20];
    NSMutableDictionary *cells = atspi(node(@"tv", @"AXOutline", nil, @[@0, @0, @400, @300], @[@"c1", @"c2"]), @"tree table", nil);
    NSMutableDictionary *items = atspi(node(@"tr", @"AXOutline", @"Folders", @[@400, @0, @200, @300], @[@"i1", @"i2"]), @"tree", nil);
    buildApp(@[@"tv", @"tr"], @[cells, atspi(node(@"c1", @"AXCell", @"Name", at, @[]), @"table cell", nil),
                                atspi(node(@"c2", @"AXCell", @"notes.txt", at, @[]), @"table cell", nil),
                                items, atspi(node(@"i1", @"AXRow", @"Inbox", at, @[]), @"tree item", nil),
                                atspi(node(@"i2", @"AXRow", @"Sent", at, @[]), @"tree item", nil)]);
    Fixture f = served();
    NSArray *top = [viewOf(f.window) accessibilityAttributeValue:NSAccessibilityChildrenAttribute];
    assert(top.count == 2);
    id gtk = top[0], tree = top[1];
    assert([[gtk accessibilityAttributeValue:NSAccessibilityRoleAttribute] isEqual:NSAccessibilityGroupRole]);
    assert(![gtk accessibilityIsIgnored]);
    assert(elementsOf(gtk, NSAccessibilityChildrenAttribute).count == 2);
    assert([gtk accessibilityAttributeValue:NSAccessibilityRowsAttribute] == nil);
    assert([[tree accessibilityAttributeValue:NSAccessibilityRoleAttribute] isEqual:NSAccessibilityOutlineRole]);
    assert(elementsOf(tree, NSAccessibilityRowsAttribute).count == 2);
    assert(f.client.depth == 0);
    printf("  ok test_a_tree_without_rows_stays_a_group_of_cells\n");
}

// Asking a GTK tree table its role looks at what is held of its cells, rather than fetching each.
static void test_a_trees_role_fetches_none_of_its_cells(void) {
    NSMutableArray *cells = [NSMutableArray array], *records = [NSMutableArray array];
    for (int i = 0; i < 50; i++) {
        NSString *ref = [NSString stringWithFormat:@"c%d", i];
        [cells addObject:ref];
        [records addObject:atspi(node(ref, @"AXCell", ref, @[@0, @0, @200, @20], @[]), @"table cell", nil)];
    }
    [records addObject:atspi(node(@"tv", @"AXOutline", nil, @[@0, @0, @400, @300], cells), @"tree table", nil)];
    buildApp(@[@"tv"], records);
    Fixture f = fixture(NO, ^NSDictionary *(NSDictionary *r) {
        if (![r[@"op"] isEqual:@"subtree"]) return serve(r);
        if (![r[@"ref"] isEqual:@"w"]) return nil;   // the cells' own fetches never answer
        NSMutableDictionary *w = [[recordOf(@"w") mutableCopy] autorelease], *tv = [[recordOf(@"tv") mutableCopy] autorelease];
        w[@"parent"] = [NSNull null];
        tv[@"parent"] = @"w";
        return @{@"records": @[w, tv], @"truncated": @YES};
    });
    [f.client serve];
    NSView *view = viewOf(f.window);
    PortholeAccessibilityElement *tree = [PortholeAccessibilityElement elementForRef:@"tv" view:(id)view];
    NSUInteger before = [f.client sentFor:@"element"].count;
    assert([[tree accessibilityAttributeValue:NSAccessibilityRoleAttribute] isEqual:NSAccessibilityGroupRole]);
    assert([f.client sentFor:@"element"].count == before);
    assert(f.client.depth == 0);
    printf("  ok test_a_trees_role_fetches_none_of_its_cells\n");
}

// A group that holds text (a paragraph, a heading, a terminal) lists its text attributes, as it
// answers them and its range ones.
static void test_a_group_with_text_lists_its_text_attributes(void) {
    NSMutableDictionary *para = atspi(node(@"p1", @"AXGroup", nil, @[@0, @0, @400, @20], @[]), @"paragraph", nil);
    para[@"value"] = @"Hello";
    para[@"length"] = @5;
    buildApp(@[@"p1"], @[para]);
    Fixture f = served();
    id group = firstChild(f.window);
    assert([[group accessibilityAttributeNames] containsObject:NSAccessibilityNumberOfCharactersAttribute]);
    assert([[group accessibilityAttributeNames] containsObject:NSAccessibilityVisibleCharacterRangeAttribute]);
    assert([[group accessibilityAttributeValue:NSAccessibilityNumberOfCharactersAttribute] isEqual:@5]);
    assert([[group accessibilityParameterizedAttributeNames] containsObject:NSAccessibilityStringForRangeParameterizedAttribute]);
    printf("  ok test_a_group_with_text_lists_its_text_attributes\n");
}

// A node a reader was handed before its record came, which turns out to be a wrapper it is shown
// past, is told as the layout of what it is shown in changing: AXCreated there would announce
// something that was there already.
static void test_a_wrapper_held_at_last_is_a_layout_change(void) {
    NSArray *box = @[@0, @0, @800, @600];
    buildApp(@[@"g1"], @[node(@"g1", @"AXGroup", @"Form", box, @[@"b1", @"e1"]), button(@"b1", @"OK", @[@10, @10, @80, @24]),
                         node(@"e1", @"AXGroup", nil, box, @[])]);
    Fixture f = fixture(NO, ^NSDictionary *(NSDictionary *r) {
        if (![r[@"op"] isEqual:@"subtree"]) return serve(r);
        if (![r[@"ref"] isEqual:@"w"]) return nil;
        NSMutableArray *records = [NSMutableArray array];
        for (NSString *ref in @[@"w", @"g1", @"b1"]) {
            NSMutableDictionary *record = [[recordOf(ref) mutableCopy] autorelease];
            record[@"parent"] = [ref isEqual:@"w"] ? (id)[NSNull null] : [ref isEqual:@"g1"] ? @"w" : @"g1";
            [records addObject:record];
        }
        return @{@"records": records, @"truncated": @YES};
    });
    [f.client serve];
    id form = firstChild(f.window);
    NSArray *kids = [form accessibilityAttributeValue:NSAccessibilityChildrenAttribute];
    assert(kids.count == 2 && [[kids[1] ref] isEqual:@"e1"]);
    [posted removeAllObjects];
    (void)[kids[1] accessibilityAttributeValue:NSAccessibilityRoleAttribute];   // fetched now
    [f.client serve];
    assert([kids[1] accessibilityIsIgnored]);
    assert(![postedFor(form) containsObject:NSAccessibilityCreatedNotification]);
    assert([postedFor(form) containsObject:NSAccessibilityLayoutChangedNotification]);
    printf("  ok test_a_wrapper_held_at_last_is_a_layout_change\n");
}

// Dimmed only when the app says so: AT-SPI's enabled or sensitive state, where the record has states.
static void test_dimmed_only_when_the_app_says_insensitive(void) {
    NSMutableDictionary *sensitive = button(@"b1", @"Send", @[@0, @0, @80, @24]);
    sensitive[@"states"] = @[@"sensitive", @"showing"];
    NSMutableDictionary *insensitive = button(@"b2", @"Delete", @[@100, @0, @80, @24]);
    insensitive[@"states"] = @[@"focusable", @"showing"];
    NSMutableDictionary *stateless = node(@"g1", @"AXTable", @"Chats", @[@0, @50, @400, @100], @[]);
    [stateless removeObjectForKey:@"states"];
    buildApp(@[@"b1", @"b2", @"g1"], @[sensitive, insensitive, stateless]);
    Fixture f = served();
    NSArray *children = [viewOf(f.window) accessibilityAttributeValue:NSAccessibilityChildrenAttribute];
    assert([[children[0] accessibilityAttributeValue:NSAccessibilityEnabledAttribute] boolValue]);
    assert(![[children[1] accessibilityAttributeValue:NSAccessibilityEnabledAttribute] boolValue]);
    assert([[children[2] accessibilityAttributeValue:NSAccessibilityEnabledAttribute] boolValue]);

    // Saved structure carries no states: it isn't dimmed while it waits for the app.
    buildApp(@[], @[]);
    saved = @[@{@"path": @"frame", @"role": @"AXGroup", @"subrole": [NSNull null], @"label": [NSNull null],
                @"frame": @[@0, @0, @800, @600], @"children": @[@"frame/table"]},
              @{@"path": @"frame/table", @"role": @"AXTable", @"subrole": [NSNull null], @"label": @"Chats",
                @"frame": @[@0, @0, @400, @300], @"children": @[]}];
    f = fixture(NO, ^NSDictionary *(NSDictionary *r) {
        return [r[@"op"] isEqual:@"subtree"] ? nil : serve(r);   // the live warm-up hasn't come yet
    });
    [f.client serve];
    children = [viewOf(f.window) accessibilityAttributeValue:NSAccessibilityChildrenAttribute];
    assert(children.count == 1);
    assert([[children[0] accessibilityAttributeValue:NSAccessibilityEnabledAttribute] boolValue]);
    assert(f.client.depth == 0);
    printf("  ok test_dimmed_only_when_the_app_says_insensitive\n");
}

// Only a control reads dimmed, and only when the app gives it states without enabled or sensitive.
// Signal's read-only grid gives neither, and is a container: never dimmed, nor its rows or cells.
// A state event about a record without states makes none up for it.
static void test_only_controls_read_dimmed(void) {
    NSArray *at = @[@0, @0, @80, @24], *quiet = @[@"focusable", @"read only", @"showing"];
    NSMutableArray *top = [NSMutableArray array], *records = [NSMutableArray array];
    NSArray *controls = @[NSAccessibilityButtonRole, NSAccessibilityCheckBoxRole, NSAccessibilityRadioButtonRole,
                          NSAccessibilityTextFieldRole, NSAccessibilityTextAreaRole, NSAccessibilityMenuItemRole,
                          NSAccessibilityPopUpButtonRole, NSAccessibilityComboBoxRole, NSAccessibilitySliderRole,
                          NSAccessibilityLinkRole];
    NSArray *containers = @[NSAccessibilityTableRole, NSAccessibilityListRole, NSAccessibilityOutlineRole,
                            NSAccessibilityGroupRole, NSAccessibilityRowRole, NSAccessibilityCellRole,
                            NSAccessibilityStaticTextRole];
    for (NSString *role in [controls arrayByAddingObjectsFromArray:containers]) {
        NSString *ref = [@"e" stringByAppendingString:role];
        NSMutableDictionary *r = node(ref, role, role, at, @[]);
        r[@"states"] = quiet;
        [top addObject:ref];
        [records addObject:r];
    }
    NSMutableDictionary *stateless = button(@"sb", @"Saved", at);
    [stateless removeObjectForKey:@"states"];
    [top addObject:@"sb"];
    [records addObject:stateless];
    buildApp(top, records);
    Fixture f = served();
    NSView *view = viewOf(f.window);
    for (NSString *role in controls) {
        id e = [PortholeAccessibilityElement elementForRef:[@"e" stringByAppendingString:role] view:(id)view];
        assert(![[e accessibilityAttributeValue:NSAccessibilityEnabledAttribute] boolValue]);
    }
    for (NSString *role in containers) {
        id e = [PortholeAccessibilityElement elementForRef:[@"e" stringByAppendingString:role] view:(id)view];
        assert([[e accessibilityAttributeValue:NSAccessibilityEnabledAttribute] boolValue]);
    }
    id sb = [PortholeAccessibilityElement elementForRef:@"sb" view:(id)view];
    [PortholeAccessibilityElement applyEvents:@[@{@"event": @"state", @"ref": @"sb", @"state": @"checked", @"on": @YES}]
                                     toMirror:f.mirror];
    assert([f.mirror recordFor:@"sb"][@"states"] == nil);
    assert([[sb accessibilityAttributeValue:NSAccessibilityEnabledAttribute] boolValue]);
    assert(f.client.depth == 0);
    printf("  ok test_only_controls_read_dimmed\n");
}

static void test_press_returns_at_once_and_sends(void) {
    buildApp(@[@"b1"], @[button(@"b1", @"OK", @[@0, @0, @80, @24])]);
    Fixture f = served();
    id b = firstChild(f.window);
    double start = cpuNow();
    [b accessibilityPerformAction:NSAccessibilityPressAction];
    assert(cpuNow() - start < 0.005);
    assert([f.client.sent.lastObject isEqual:(@{@"op": @"press", @"ref": @"b1"})]);
    assert(f.client.unanswered == 1);
    // Focus goes the same way.
    [b accessibilitySetValue:@YES forAttribute:NSAccessibilityFocusedAttribute];
    assert([f.client.sent.lastObject isEqual:(@{@"op": @"focus_element", @"ref": @"b1"})]);
    assert(f.client.depth == 0);
    printf("  ok test_press_returns_at_once_and_sends\n");
}

// VoiceOver's press in Signal sent nothing. Through AppKit (axprobe on this fixture), the element at
// a chat's place is the text inside its button, which offered no press, and AppKit performed AXPress
// on it without asking: nothing was sent. VoiceOver's cursor rests there, or on the row. What holds
// the place of a pressable answers for it: text inside it (Chromium's clickAncestor says so), and a
// row or cell holding one pressable. Text pressing nothing offers no press.
static void test_a_press_inside_or_around_a_pressable_presses_it(void) {
    buildSignal();
    Fixture f = served();
    NSView *view = viewOf(f.window);
    NSRect screen = screenFrameOf(view);
    id atChat = [view accessibilityHitTest:NSMakePoint(NSMinX(screen) + 50, NSMaxY(screen) - 330)];
    assert([[atChat ref] isEqual:@"t5"]);
    for (NSString *ref in @[@"t5", @"r5", @"c5", @"b5"]) {
        id element = [PortholeAccessibilityElement elementForRef:ref view:(id)view];
        assert([[element accessibilityActionNames] isEqual:@[NSAccessibilityPressAction]]);
        [element accessibilityPerformAction:NSAccessibilityPressAction];
        assert([f.client.sent.lastObject isEqual:(@{@"op": @"press", @"ref": @"b5"})]);
    }
    NSUInteger sent = f.client.sent.count;
    id title = [PortholeAccessibilityElement elementForRef:@"h5" view:(id)view];
    assert([[title accessibilityActionNames] isEqual:@[]]);
    [title accessibilityPerformAction:NSAccessibilityPressAction];
    assert(f.client.sent.count == sent);
    // The grid holds many pressables: pressing it is no guess at one.
    id grid = [PortholeAccessibilityElement elementForRef:@"grid" view:(id)view];
    assert([[grid accessibilityActionNames] isEqual:@[]]);
    assert(f.client.depth == 0);

    // Nor is a row whose second button isn't held yet: it presses nothing until that is known.
    buildSignal();
    NSMutableDictionary *second = atspi(button(@"k5", @"Mute", @[@250, @300, @40, @40]), @"button", nil);
    second[@"actions"] = @[@"press"];
    app[@"c5"][@"children"] = @[@"b5", @"k5"];
    f = fixture(NO, ^NSDictionary *(NSDictionary *r) {
        if ([r[@"op"] isEqual:@"subtree"]) {   // the warm-up didn't reach it
            NSMutableDictionary *reply = [[serve(r) mutableCopy] autorelease];
            reply[@"records"] = [reply[@"records"] filteredArrayUsingPredicate:
                                 [NSPredicate predicateWithFormat:@"ref != 'k5'"]];
            reply[@"truncated"] = @YES;
            return reply;
        }
        return serve(r);
    });
    app[@"k5"] = second;
    [f.client serve];
    view = viewOf(f.window);
    id row = [PortholeAccessibilityElement elementForRef:@"r5" view:(id)view];
    assert([[row accessibilityActionNames] isEqual:@[]]);
    printf("  ok test_a_press_inside_or_around_a_pressable_presses_it\n");
}

// With Chromium's action names read at last, every node says clickAncestor, as some ancestor high
// up (React's root, a pane) listens for clicks: its own action is "click". A row's or cell's one
// pressable is what it presses, never that container; text inside a control presses the control;
// a group, or text whose nearest pressable is no control, offers no press at all.
static void test_a_press_never_lands_on_a_clickable_container(void) {
    buildSignal();
    for (NSString *ref in @[@"p3", @"p17"])   // a pane above the title, and the list's own pane
        app[ref][@"actions"] = @[@"click", @"clickAncestor", @"showContextMenu"];
    Fixture f = served();
    NSView *view = viewOf(f.window);
    id chat = [PortholeAccessibilityElement elementForRef:@"b5" view:(id)view];
    assert([app[@"b5"][@"actions"] isEqual:(@[@"press", @"clickAncestor", @"showContextMenu"])]);
    for (NSString *ref in @[@"r5", @"c5", @"t5", @"b5"]) {
        id element = [PortholeAccessibilityElement elementForRef:ref view:(id)view];
        assert([[element accessibilityActionNames] isEqual:@[NSAccessibilityPressAction]]);
        [element accessibilityPerformAction:NSAccessibilityPressAction];
        assert([f.client.sent.lastObject isEqual:(@{@"op": @"press", @"ref": @"b5"})]);
    }
    assert([[chat accessibilityActionNames] isEqual:@[NSAccessibilityPressAction]]);
    NSUInteger sent = f.client.sent.count;
    for (NSString *ref in @[@"x5", @"h5", @"p4", @"p18", @"grid"]) {
        id element = [PortholeAccessibilityElement elementForRef:ref view:(id)view];
        assert([[element accessibilityActionNames] isEqual:@[]]);
        [element accessibilityPerformAction:NSAccessibilityPressAction];
    }
    assert(f.client.sent.count == sent);
    // The container itself presses itself.
    id pane = [PortholeAccessibilityElement elementForRef:@"p17" view:(id)view];
    assert([[pane accessibilityActionNames] isEqual:@[NSAccessibilityPressAction]]);
    assert(f.client.depth == 0);
    printf("  ok test_a_press_never_lands_on_a_clickable_container\n");
}

// Chromium's own verbs for a checkbox (check, uncheck) and an option or tab (select) activate it:
// it presses, and text inside it presses it.
static void test_check_uncheck_and_select_activate(void) {
    NSMutableDictionary *box = atspi(button(@"k1", @"Mute", @[@0, @0, @80, @24]), @"check box", nil);
    box[@"role"] = NSAccessibilityCheckBoxRole;
    box[@"actions"] = @[@"check", @"clickAncestor", @"showContextMenu"];
    box[@"children"] = @[@"kt"];
    NSMutableDictionary *tab = atspi(button(@"tb", @"Chats", @[@0, @30, @80, @24]), @"page tab", nil);
    tab[@"role"] = NSAccessibilityRadioButtonRole;
    tab[@"actions"] = @[@"select", @"clickAncestor"];
    NSMutableDictionary *said = atspi(node(@"kt", @"AXStaticText", @"Mute", @[@0, @0, @80, @24], @[]), @"static", nil);
    said[@"actions"] = @[@"clickAncestor", @"showContextMenu"];
    buildApp(@[@"k1", @"tb"], @[box, tab, said]);
    Fixture f = served();
    NSView *view = viewOf(f.window);
    for (NSArray *pair in @[@[@"k1", @"k1"], @[@"kt", @"k1"], @[@"tb", @"tb"]]) {
        id element = [PortholeAccessibilityElement elementForRef:pair[0] view:(id)view];
        assert([[element accessibilityActionNames] isEqual:@[NSAccessibilityPressAction]]);
        [element accessibilityPerformAction:NSAccessibilityPressAction];
        assert([f.client.sent.lastObject isEqual:(@{@"op": @"press", @"ref": pair[1]})]);
    }
    assert(f.client.depth == 0);
    printf("  ok test_check_uncheck_and_select_activate\n");
}

static NSString *const OKPath = @"frame/push button[0]=OK";
static NSString *const CancelPath = @"frame/push button[1]=Cancel";

static void test_action_on_provisional_waits_for_confirm(void) {
    buildApp(@[], @[]);
    saved = @[@{@"path": @"frame", @"role": @"AXGroup", @"subrole": [NSNull null], @"label": [NSNull null],
                @"frame": @[@0, @0, @800, @600], @"children": @[OKPath, CancelPath]},
              @{@"path": OKPath, @"role": @"AXButton", @"subrole": [NSNull null], @"label": @"OK",
                @"frame": @[@10, @10, @80, @24], @"children": @[]},
              @{@"path": CancelPath, @"role": @"AXButton", @"subrole": [NSNull null], @"label": @"Cancel",
                @"frame": @[@100, @10, @80, @24], @"children": @[]}];
    Fixture f = fixture(NO, ^NSDictionary *(NSDictionary *r) {
        return [r[@"op"] isEqual:@"subtree"] ? nil : serve(r);   // the live warm-up hasn't come yet
    });
    [f.client serve];
    NSArray *children = [viewOf(f.window) accessibilityAttributeValue:NSAccessibilityChildrenAttribute];
    assert(children.count == 2);
    id ok = children[0], cancel = children[1];
    assert([[ok accessibilityAttributeValue:NSAccessibilityTitleAttribute] isEqual:@"OK"]);
    assert([[ok accessibilityActionNames] isEqual:@[NSAccessibilityPressAction]]);
    double start = cpuNow();
    [ok accessibilityPerformAction:NSAccessibilityPressAction];
    [cancel accessibilityPerformAction:NSAccessibilityPressAction];
    assert(cpuNow() - start < 0.005);
    assert([[f.client sentFor:@"press"] count] == 0);   // queued: the app doesn't know them by these names

    // Confirmed live: sent, under its live ref, and still the same element.
    NSMutableDictionary *live = button(@"app/1", @"OK", @[@10, @10, @80, @24]);
    live[@"parent"] = @"w";
    [PortholeAccessibilityElement applyEvents:@[@{@"event": @"confirm", @"window": @"w", @"path": OKPath, @"ref": @"app/1", @"record": live}]
                                     toMirror:f.mirror];
    assert([[f.client sentFor:@"press"] isEqual:(@[@{@"op": @"press", @"ref": @"app/1"}])]);
    assert([[ok ref] isEqual:@"app/1"]);
    assert([viewOf(f.window) accessibilityAttributeValue:NSAccessibilityChildrenAttribute][0] == ok);
    [ok accessibilityPerformAction:NSAccessibilityPressAction];
    assert([[f.client sentFor:@"press"] count] == 2);

    // Gone: dropped, and the reader is told it went.
    [cancel retain];
    [PortholeAccessibilityElement applyEvents:@[@{@"event": @"confirm", @"window": @"w", @"path": CancelPath, @"ref": [NSNull null],
                                                  @"record": [NSNull null]}] toMirror:f.mirror];
    assert([[f.client sentFor:@"press"] count] == 2);
    assert([postedFor(cancel) containsObject:NSAccessibilityUIElementDestroyedNotification]);
    [cancel release];
    printf("  ok test_action_on_provisional_waits_for_confirm\n");
}

// A compose window opens beside the main window: both are frames whose saved structure holds the
// same paths. A press on the compose window's button, before its confirm, waits for it, and then
// goes to the compose window's button, never to the main window's.
static void test_press_in_a_second_window_acts_on_its_own_node(void) {
    static const long Xid2 = 0x2a00042;
    buildApp(@[], @[]);
    saved = @[@{@"path": @"frame", @"role": @"AXGroup", @"subrole": [NSNull null], @"label": [NSNull null],
                @"frame": @[@0, @0, @800, @600], @"children": @[OKPath]},
              @{@"path": OKPath, @"role": @"AXButton", @"subrole": [NSNull null], @"label": @"OK",
                @"frame": @[@10, @10, @80, @24], @"children": @[]}];
    Fixture f = fixture(NO, ^NSDictionary *(NSDictionary *r) {
        if ([r[@"op"] isEqual:@"window"] && [r[@"xid"] isEqual:@(Xid2)]) return @{@"ref": @"w2"};
        return [r[@"op"] isEqual:@"subtree"] ? nil : serve(r);   // the live warm-ups haven't come yet
    });
    PortholeWindow *compose = [[[PortholeWindow alloc] initWithSession:NULL wid:5 frame:NSMakeRect(0, 0, 800, 600)
                                                      overrideRedirect:NO parentTopLeft:NSZeroPoint
                                                                 title:@"Compose" xid:Xid2] autorelease];
    __block PortholeWindow *main = f.window;
    f.mirror.changed = ^(NSString *ref, NSString *what) {
        [main accessibilityChanged:ref what:what claim:NO];
        [compose accessibilityChanged:ref what:what claim:NO];
    };
    compose.accessibilityMirror = f.mirror;
    [f.client serve];
    id mainOK = firstChild(f.window), composeOK = firstChild(compose);
    NSMutableDictionary *live = button(@"app/1", @"OK", @[@10, @10, @80, @24]);
    live[@"parent"] = @"w";
    [PortholeAccessibilityElement applyEvents:@[@{@"event": @"confirm", @"window": @"w", @"path": OKPath,
                                                  @"ref": @"app/1", @"record": live}] toMirror:f.mirror];
    assert([[mainOK ref] isEqual:@"app/1"]);
    assert(![[composeOK ref] isEqual:@"app/1"]);
    [composeOK accessibilityPerformAction:NSAccessibilityPressAction];
    assert([[f.client sentFor:@"press"] count] == 0);   // held for the compose window's confirm
    NSMutableDictionary *live2 = button(@"app/9", @"OK", @[@10, @10, @80, @24]);
    live2[@"parent"] = @"w2";
    [PortholeAccessibilityElement applyEvents:@[@{@"event": @"confirm", @"window": @"w2", @"path": OKPath,
                                                  @"ref": @"app/9", @"record": live2}] toMirror:f.mirror];
    assert([[f.client sentFor:@"press"] isEqual:(@[@{@"op": @"press", @"ref": @"app/9"}])]);
    assert([[composeOK ref] isEqual:@"app/9"]);
    compose.accessibilityMirror = nil;
    printf("  ok test_press_in_a_second_window_acts_on_its_own_node\n");
}

// The warm-up, sent right behind provisional, lands before the confirms. The window lists a child
// that isn't showing (app/9: the warm-up leaves it out); the confirm lists it all the same, and no
// element appears for it.
static void test_confirm_after_the_warm_up_adds_no_hidden_child(void) {
    buildApp(@[@"app/1", @"app/9"], @[button(@"app/1", @"OK", @[@10, @10, @80, @24])]);
    saved = @[@{@"path": @"frame", @"role": @"AXGroup", @"subrole": [NSNull null], @"label": [NSNull null],
                @"frame": @[@0, @0, @800, @600], @"children": @[OKPath]},
              @{@"path": OKPath, @"role": @"AXButton", @"subrole": [NSNull null], @"label": @"OK",
                @"frame": @[@10, @10, @80, @24], @"children": @[]}];
    Fixture f = served();
    NSArray *before = [viewOf(f.window) accessibilityAttributeValue:NSAccessibilityChildrenAttribute];
    assert(before.count == 1 && [[before[0] ref] isEqual:@"app/1"]);
    [posted removeAllObjects];
    NSMutableDictionary *ok = button(@"app/1", @"OK", @[@10, @10, @80, @24]);
    ok[@"parent"] = @"w";
    [PortholeAccessibilityElement applyEvents:@[
        @{@"event": @"confirm", @"window": @"w", @"path": @"frame", @"ref": @"w", @"record": recordOf(@"w")},
        @{@"event": @"confirm", @"window": @"w", @"path": OKPath, @"ref": @"app/1", @"record": ok}] toMirror:f.mirror];
    NSArray *after = [viewOf(f.window) accessibilityAttributeValue:NSAccessibilityChildrenAttribute];
    assert(after.count == 1 && after[0] == before[0]);
    for (NSArray *p in posted) assert(![p[1] isEqual:NSAccessibilityCreatedNotification]);
    printf("  ok test_confirm_after_the_warm_up_adds_no_hidden_child\n");
}

// The live warm-up lands before a saved button's confirm, and the reader reads the live button
// meanwhile. At the confirm, one element answers for the button: the saved one sends the press it
// held under the live ref, and goes.
static void test_confirm_after_the_live_node_has_an_element_leaves_one(void) {
    buildApp(@[@"app/1"], @[button(@"app/1", @"OK", @[@10, @10, @80, @24])]);
    saved = @[@{@"path": @"frame", @"role": @"AXGroup", @"subrole": [NSNull null], @"label": [NSNull null],
                @"frame": @[@0, @0, @800, @600], @"children": @[OKPath]},
              @{@"path": OKPath, @"role": @"AXButton", @"subrole": [NSNull null], @"label": @"OK",
                @"frame": @[@10, @10, @80, @24], @"children": @[]}];
    __block BOOL warm = NO;
    Fixture f = fixture(NO, ^NSDictionary *(NSDictionary *r) {
        return [r[@"op"] isEqual:@"subtree"] && !warm ? nil : serve(r);
    });
    [f.client serve];
    id savedOK = firstChild(f.window);
    [savedOK accessibilityPerformAction:NSAccessibilityPressAction];   // held
    warm = YES;
    [f.mirror warmWindow:@"w"];
    [f.client serve];
    id liveOK = firstChild(f.window);
    assert(liveOK != savedOK && [[liveOK ref] isEqual:@"app/1"]);
    NSMutableDictionary *live = button(@"app/1", @"OK", @[@10, @10, @80, @24]);
    live[@"parent"] = @"w";
    [savedOK retain];
    [PortholeAccessibilityElement applyEvents:@[@{@"event": @"confirm", @"window": @"w", @"path": OKPath,
                                                  @"ref": @"app/1", @"record": live}] toMirror:f.mirror];
    assert([[f.client sentFor:@"press"] isEqual:(@[@{@"op": @"press", @"ref": @"app/1"}])]);
    assert([postedFor(savedOK) containsObject:NSAccessibilityUIElementDestroyedNotification]);
    assert([[savedOK accessibilityAttributeValue:NSAccessibilityRoleAttribute] isEqual:NSAccessibilityUnknownRole]);
    assert(firstChild(f.window) == liveOK);
    [savedOK release];
    printf("  ok test_confirm_after_the_live_node_has_an_element_leaves_one\n");
}

// 10.9's AppKit asks an element whether it is ignored as it posts about it (and drops the post for
// one that is). This hook asks as AppKit does, and what else a reader might ask then.
static NSMutableArray *askedAtPost;
static void appkitPost(id element, NSString *notification) {
    if (![element isKindOfClass:[PortholeAccessibilityElement class]]) return;
    [askedAtPost addObject:@[element, notification, @([element accessibilityIsIgnored]),
                             [element accessibilityAttributeValue:NSAccessibilityRoleAttribute] ?: @""]];
}

// An element that goes says so as gone: detached first, it answers neither ignored (which would
// drop the post) nor anything from the copy, and asking it makes no element meanwhile.
static void test_an_element_goes_detached_before_it_says_so(void) {
    NSArray *box = @[@0, @0, @800, @600], *at = @[@0, @0, @200, @20];
    buildApp(@[@"p1", @"tv"], @[node(@"p1", @"AXGroup", nil, box, @[@"b1"]), button(@"b1", @"OK", @[@10, @10, @80, @24]),
                                atspi(node(@"tv", @"AXOutline", nil, @[@0, @0, @400, @300], @[@"c1", @"c2"]), @"tree table", nil),
                                atspi(node(@"c1", @"AXCell", @"Name", at, @[]), @"table cell", nil),
                                atspi(node(@"c2", @"AXCell", @"notes.txt", at, @[]), @"table cell", nil)]);
    Fixture f = served();
    NSView *view = viewOf(f.window);
    NSArray *handed = [view accessibilityAttributeValue:NSAccessibilityChildrenAttribute];   // b1 and tv
    assert(handed.count == 2);
    PortholeAccessibilityElement *p1 = [PortholeAccessibilityElement elementForRef:@"p1" view:(id)view];
    assert([p1 accessibilityIsIgnored]);   // never handed to AppKit: nothing to tell it
    // A GTK tree table whose cells have no elements yet: working out whether it is ignored gathers them.
    NSMapTable *elements = [(id<PortholeAccessibilityHost>)view a11yElements];
    [elements removeObjectForKey:@"c1"];
    [elements removeObjectForKey:@"c2"];
    PortholeAccessibilityElement *tv = [[elements objectForKey:@"tv"] retain];
    assert([handed containsObject:tv]);
    [p1 retain];
    askedAtPost = [NSMutableArray array];
    PortholeAccessibilityPostNotification = appkitPost;
    [PortholeAccessibilityElement forgetView:(NSView<PortholeAccessibilityHost> *)view];
    assert(askedAtPost.count == handed.count);   // each AppKit holds, once
    for (NSArray *post in askedAtPost) {
        assert([handed containsObject:post[0]]);
        assert([post[1] isEqual:NSAccessibilityUIElementDestroyedNotification]);
        assert(![post[2] boolValue]);
        assert([post[3] isEqual:NSAccessibilityUnknownRole]);
    }
    assert(elements.count == 0);
    [tv release];
    [p1 release];

    // A saved element that another answers for goes the same way at its confirm.
    buildApp(@[@"app/1"], @[button(@"app/1", @"OK", @[@10, @10, @80, @24])]);
    saved = @[@{@"path": @"frame", @"role": @"AXGroup", @"subrole": [NSNull null], @"label": [NSNull null],
                @"frame": @[@0, @0, @800, @600], @"children": @[OKPath]},
              @{@"path": OKPath, @"role": @"AXButton", @"subrole": [NSNull null], @"label": @"OK",
                @"frame": @[@10, @10, @80, @24], @"children": @[]}];
    __block BOOL warm = NO;
    f = fixture(NO, ^NSDictionary *(NSDictionary *r) { return [r[@"op"] isEqual:@"subtree"] && !warm ? nil : serve(r); });
    [f.client serve];
    id savedOK = [firstChild(f.window) retain];
    warm = YES;
    [f.mirror warmWindow:@"w"];
    [f.client serve];
    (void)firstChild(f.window);
    NSMutableDictionary *live = button(@"app/1", @"OK", @[@10, @10, @80, @24]);
    live[@"parent"] = @"w";
    askedAtPost = [NSMutableArray array];
    PortholeAccessibilityPostNotification = appkitPost;
    [PortholeAccessibilityElement applyEvents:@[@{@"event": @"confirm", @"window": @"w", @"path": OKPath,
                                                  @"ref": @"app/1", @"record": live}] toMirror:f.mirror];
    NSUInteger destroyed = 0;
    for (NSArray *post in askedAtPost) {
        if (post[0] != savedOK || ![post[1] isEqual:NSAccessibilityUIElementDestroyedNotification]) continue;
        destroyed++;
        assert(![post[2] boolValue] && [post[3] isEqual:NSAccessibilityUnknownRole]);
    }
    assert(destroyed == 1);
    [savedOK release];
    PortholeAccessibilityPostNotification = capturePost;
    printf("  ok test_an_element_goes_detached_before_it_says_so\n");
}

// Saved structure must arrive before the live tree to be worth having, so the live warm-up isn't
// held back for it: once the window is found, both are asked at once, and whichever lands first
// answers (live nodes replace saved ones).
static void test_saved_structure_and_warm_up_are_asked_together(void) {
    buildApp(@[@"t1"], @[textField(@"t1", @"hello")]);
    Fixture f = fixture(NO, nil);
    assert(f.client.sent.count == 1 && [f.client.sent[0][@"op"] isEqual:@"window"]);
    [f.client serveNext];
    assert(f.client.unanswered == 2);
    assert([[f.client sentFor:@"provisional"] count] == 1);
    assert([[f.client sentFor:@"subtree"] isEqual:(@[@{@"op": @"subtree", @"ref": @"w", @"limit": @2000}])]);
    [f.client serve];
    assert([[[viewOf(f.window) accessibilityAttributeValue:NSAccessibilityChildrenAttribute][0] ref] isEqual:@"t1"]);
    printf("  ok test_saved_structure_and_warm_up_are_asked_together\n");
}

// A press held on a saved button when the connection drops is dropped, never sent: after the
// reset the app may show something else there. The button is gone, and the window is warmed again.
static void test_reset_drops_an_action_held_on_a_saved_node(void) {
    buildApp(@[], @[]);
    saved = @[@{@"path": @"frame", @"role": @"AXGroup", @"subrole": [NSNull null], @"label": [NSNull null],
                @"frame": @[@0, @0, @800, @600], @"children": @[OKPath]},
              @{@"path": OKPath, @"role": @"AXButton", @"subrole": [NSNull null], @"label": @"OK",
                @"frame": @[@10, @10, @80, @24], @"children": @[]}];
    Fixture f = fixture(NO, ^NSDictionary *(NSDictionary *r) {
        return [r[@"op"] isEqual:@"subtree"] ? nil : serve(r);
    });
    [f.client serve];
    id ok = [firstChild(f.window) retain];
    [ok accessibilityPerformAction:NSAccessibilityPressAction];
    NSUInteger subtrees = [[f.client sentFor:@"subtree"] count];
    [PortholeAccessibilityElement applyEvents:@[@{@"event": @"reset"}] toMirror:f.mirror];
    assert([postedFor(ok) containsObject:NSAccessibilityUIElementDestroyedNotification]);
    assert([[f.client sentFor:@"subtree"] count] == subtrees + 1);
    NSMutableDictionary *live = button(@"app/1", @"OK", @[@10, @10, @80, @24]);
    live[@"parent"] = @"w";
    [PortholeAccessibilityElement applyEvents:@[@{@"event": @"confirm", @"window": @"w", @"path": OKPath,
                                                  @"ref": @"app/1", @"record": live}] toMirror:f.mirror];
    assert([[f.client sentFor:@"press"] count] == 0);
    [ok release];
    printf("  ok test_reset_drops_an_action_held_on_a_saved_node\n");
}

static void test_focused_text_prefetched_on_focus(void) {
    buildApp(@[@"t1"], @[textField(@"t1", @"hello")]);
    Fixture f = served();
    id field = firstChild(f.window);
    NSUInteger before = f.client.sent.count;
    NSMutableDictionary *record = textField(@"t1", @"hello");
    [PortholeAccessibilityElement applyEvents:@[event(@"focus", record)] toMirror:f.mirror];
    NSArray *asked = [f.client.sent subarrayWithRange:NSMakeRange(before, f.client.sent.count - before)];
    assert(![[asked valueForKey:@"op"] containsObject:@"text"]);   // the focus event carries the text
    assert([[field accessibilityAttributeValue:NSAccessibilityValueAttribute] isEqual:@"hello"]);
    assert([asked containsObject:(@{@"op": @"range_extents", @"ref": @"t1", @"start": @1, @"end": @2})]);
    assert([asked containsObject:(@{@"op": @"range_extents", @"ref": @"t1", @"start": @2, @"end": @3})]);
    [f.client serve];
    // The characters around the caret are answered from the copy.
    before = f.client.sent.count;
    NSValue *bounds = [field accessibilityAttributeValue:NSAccessibilityBoundsForRangeParameterizedAttribute
                                            forParameter:[NSValue valueWithRange:NSMakeRange(1, 2)]];
    NSRect expected = PortholeMacRectFromRoot(NSMakeRect(20, 20, 20, 30), NSZeroPoint, screenFrameOf(viewOf(f.window)), 1);
    assert(bounds && NSEqualRects([bounds rectValue], expected));
    NSRect screen = screenFrameOf(viewOf(f.window));
    NSValue *at = [field accessibilityAttributeValue:NSAccessibilityRangeForPositionParameterizedAttribute
                                        forParameter:[NSValue valueWithPoint:NSMakePoint(NSMinX(screen) + 35, NSMaxY(screen) - 30)]];
    assert(at && NSEqualRanges([at rangeValue], NSMakeRange(2, 1)));
    assert(f.client.sent.count == before);
    // A caret that moves brings the characters around it.
    record[@"caret"] = @4;
    [PortholeAccessibilityElement applyEvents:@[event(@"caret", record)] toMirror:f.mirror];
    assert([[f.client.sent.lastObject objectForKey:@"op"] isEqual:@"range_extents"]);
    assert([[f.client.sent.lastObject objectForKey:@"start"] isEqual:@4]);
    printf("  ok test_focused_text_prefetched_on_focus\n");
}

static void test_string_for_range_from_held_text(void) {
    NSMutableDictionary *label = node(@"l1", @"AXStaticText", nil, @[@10, @100, @110, @20], @[]);
    label[@"length"] = @11;
    label[@"fulltext"] = @"hello world";   // the service's record didn't carry it
    buildApp(@[@"t1", @"l1"], @[textField(@"t1", @"hello"), label]);
    Fixture f = served();
    NSArray *children = [viewOf(f.window) accessibilityAttributeValue:NSAccessibilityChildrenAttribute];
    id field = children[0], l = children[1];
    NSUInteger before = f.client.sent.count;
    assert([[field accessibilityAttributeValue:NSAccessibilityStringForRangeParameterizedAttribute
                                  forParameter:[NSValue valueWithRange:NSMakeRange(1, 3)]] isEqual:@"ell"]);
    assert([[field accessibilityAttributeValue:NSAccessibilityStringForRangeParameterizedAttribute
                                  forParameter:[NSValue valueWithRange:NSMakeRange(3, 9)]] isEqual:@"lo"]);
    assert([[field accessibilityAttributeValue:NSAccessibilityRangeForLineParameterizedAttribute forParameter:@0] rangeValue].length == 5);
    assert(f.client.sent.count == before);

    // Text not held: empty now, fetched, and the reader told to ask again.
    assert([[l accessibilityAttributeValue:NSAccessibilityStringForRangeParameterizedAttribute
                              forParameter:[NSValue valueWithRange:NSMakeRange(6, 5)]] isEqual:@""]);
    assert([[f.client.sent.lastObject objectForKey:@"op"] isEqual:@"text"]);
    [f.client serve];
    assert([postedFor(l) containsObject:NSAccessibilitySelectedTextChangedNotification]);
    assert([[l accessibilityAttributeValue:NSAccessibilityStringForRangeParameterizedAttribute
                              forParameter:[NSValue valueWithRange:NSMakeRange(6, 5)]] isEqual:@"world"]);
    // Bounds not held, likewise.
    [posted removeAllObjects];
    assert([l accessibilityAttributeValue:NSAccessibilityBoundsForRangeParameterizedAttribute
                             forParameter:[NSValue valueWithRange:NSMakeRange(6, 5)]] == nil);
    assert([f.client.sent.lastObject isEqual:(@{@"op": @"range_extents", @"ref": @"l1", @"start": @6, @"end": @11})]);
    [f.client serve];
    assert([postedFor(l) containsObject:NSAccessibilitySelectedTextChangedNotification]);
    assert([l accessibilityAttributeValue:NSAccessibilityBoundsForRangeParameterizedAttribute
                             forParameter:[NSValue valueWithRange:NSMakeRange(6, 5)]] != nil);
    assert(f.client.depth == 0);
    printf("  ok test_string_for_range_from_held_text\n");
}

static void test_window_move_refreshes_frames(void) {
    buildApp(@[@"t1"], @[textField(@"t1", @"hello")]);
    Fixture f = served();
    NSUInteger before = f.client.sent.count;
    NSRect frame = f.window.nativeWindow.frame;
    [f.window.nativeWindow setFrameOrigin:NSMakePoint(frame.origin.x + 20, frame.origin.y)];
    assert(f.client.sent.count == before + 1);
    NSDictionary *asked = f.client.sent.lastObject;
    assert([asked[@"op"] isEqual:@"extents"]);
    assert([[NSSet setWithArray:asked[@"refs"]] isEqual:([NSSet setWithArray:@[@"w", @"t1"]])]);
    [f.client serve];
    [f.window.nativeWindow setFrame:NSInsetRect(f.window.nativeWindow.frame, -10, -10) display:NO];   // resized
    assert([[f.client.sent.lastObject objectForKey:@"op"] isEqual:@"extents"]);
    [f.client serve];
    // A list that changed, or something shown or hidden, moves what is around it: refreshed too,
    // while a reader is asking about the window.
    (void)[viewOf(f.window) accessibilityAttributeValue:NSAccessibilityChildrenAttribute];
    NSUInteger extents = [[f.client sentFor:@"extents"] count];
    [PortholeAccessibilityElement applyEvents:@[@{@"event": @"children", @"ref": @"w"},
                                                @{@"event": @"state", @"ref": @"t1", @"state": @"showing", @"on": @NO}]
                                     toMirror:f.mirror];
    assert([[f.client sentFor:@"extents"] count] == extents + 1);
    // Closing forgets it.
    [f.client serve];
    [f.window.nativeWindow close];
    assert([f.mirror recordFor:@"w"] == nil && [f.mirror recordFor:@"t1"] == nil);
    printf("  ok test_window_move_refreshes_frames\n");
}

// --- what the app's own events cost while nobody reads ---

static void test_events_without_asking_send_nothing(void) {
    buildApp(@[@"t1"], @[textField(@"t1", @"hello")]);
    Fixture f = served();
    NSMutableDictionary *record = textField(@"t1", @"hello");
    [PortholeAccessibilityElement applyEvents:@[event(@"focus", record)] toMirror:f.mirror];
    [f.client serve];
    fakeNow += 2;   // no reader for two seconds
    NSUInteger extents = [[f.client sentFor:@"extents"] count], ranges = [[f.client sentFor:@"range_extents"] count];
    for (int i = 0; i < 20; i++) {
        record[@"caret"] = @(i % 5);
        [PortholeAccessibilityElement applyEvents:@[@{@"event": @"children", @"ref": @"w"}, event(@"caret", record),
                                                    @{@"event": @"state", @"ref": @"t1", @"state": @"showing", @"on": @YES}]
                                         toMirror:f.mirror];
        [f.client serve];
    }
    assert([[f.client sentFor:@"extents"] count] == extents);
    assert([[f.client sentFor:@"range_extents"] count] == ranges);
    // A reader comes back: the window it asks about, stale, is refreshed once.
    (void)[viewOf(f.window) accessibilityAttributeValue:NSAccessibilityChildrenAttribute];
    assert([[f.client sentFor:@"extents"] count] == extents + 1);
    [f.client serve];
    (void)[viewOf(f.window) accessibilityAttributeValue:NSAccessibilityChildrenAttribute];
    (void)[firstChild(f.window) accessibilityAttributeValue:NSAccessibilityValueAttribute];
    assert([[f.client sentFor:@"extents"] count] == extents + 1);
    printf("  ok test_events_without_asking_send_nothing\n");
}

static void test_one_layout_changed_per_refresh(void) {
    NSMutableArray *top = [NSMutableArray array], *records = [NSMutableArray array];
    for (int i = 0; i < 30; i++) {
        NSString *ref = [NSString stringWithFormat:@"b%d", i];
        [top addObject:ref];
        [records addObject:button(ref, ref, @[@(i * 20), @0, @20, @20])];
    }
    buildApp(top, records);
    Fixture f = served();
    sweep(viewOf(f.window), 0);   // an element for every node
    for (NSDictionary *r in records) app[r[@"ref"]][@"extents"] = @[@([r[@"extents"][0] integerValue] + 5), @0, @20, @20];
    [posted removeAllObjects];
    NSRect frame = f.window.nativeWindow.frame;
    [f.window.nativeWindow setFrameOrigin:NSMakePoint(frame.origin.x + 20, frame.origin.y)];
    [f.client serve];
    NSUInteger layouts = 0;
    for (NSArray *p in posted) if ([p[1] isEqual:NSAccessibilityLayoutChangedNotification]) layouts++;
    assert(layouts == 1);
    assert([postedFor(viewOf(f.window)) isEqual:@[NSAccessibilityLayoutChangedNotification]]);
    assert(NSMinX(frameOf([viewOf(f.window) accessibilityAttributeValue:NSAccessibilityChildrenAttribute][1])) ==
           NSMinX(screenFrameOf(viewOf(f.window))) + 25);
    printf("  ok test_one_layout_changed_per_refresh\n");
}

static void test_reattach_throttled(void) {
    buildApp(@[@"t1"], @[textField(@"t1", @"hello")]);
    Fixture f = fixture(NO, ^NSDictionary *(NSDictionary *r) {
        return [r[@"op"] isEqual:@"window"] ? @{@"ref": [NSNull null]} : serve(r);
    });
    [f.client serve];
    NSView *view = viewOf(f.window);
    NSMutableArray *askedAt = [NSMutableArray arrayWithObject:@(fakeNow)];
    for (int i = 0; i < 60; i++) {   // a reader sitting on a window the app doesn't match
        NSUInteger before = [[f.client sentFor:@"window"] count];
        (void)[view accessibilityAttributeValue:NSAccessibilityChildrenAttribute];
        [f.client serve];
        if ([[f.client sentFor:@"window"] count] > before) [askedAt addObject:@(fakeNow)];
        fakeNow += 0.4;
    }
    // Soon at first (the app may not have registered its window yet), then every 5 s at most.
    assert(askedAt.count <= 9);
    for (NSUInteger i = askedAt.count - 2; i < askedAt.count; i++)
        assert([askedAt[i] doubleValue] - [askedAt[i - 1] doubleValue] >= 5.0);
    printf("  ok test_reattach_throttled\n");
}

static void test_window_the_app_shows_late_is_found_soon(void) {
    buildApp(@[@"t1"], @[textField(@"t1", @"hello")]);
    __block int lookups = 0;
    Fixture f = fixture(NO, ^NSDictionary *(NSDictionary *r) {   // the app registers it at the third
        if ([r[@"op"] isEqual:@"window"] && ++lookups < 3) return @{@"ref": [NSNull null]};
        return serve(r);
    });
    double shown = now();   // the retries run on the real run loop, so on the real clock here
    f.mirror.clock = ^NSTimeInterval { return 1000 + (now() - shown); };
    [f.client serve];
    NSView *view = viewOf(f.window);
    assert([[view accessibilityAttributeValue:NSAccessibilityChildrenAttribute] count] == 0);
    // Nobody asks again (VoiceOver read the empty window once): the viewer looks again by itself.
    while ([[f.client sentFor:@"subtree"] count] == 0 && now() - shown < 5) {
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
        [f.client serve];
    }
    assert(lookups == 3);
    // Well inside the 5 s a reader would otherwise wait: the retries are 0.25 s then 0.5 s apart.
    // Run-loop timers keep the wall clock, so the bound leaves room for a loaded machine.
    assert(now() - shown < 3.0);
    assert([[view accessibilityAttributeValue:NSAccessibilityChildrenAttribute] count] == 1);
    printf("  ok test_window_the_app_shows_late_is_found_soon\n");
}

static void test_key_rewarms_only_when_stale(void) {
    buildApp(@[@"t1"], @[textField(@"t1", @"hello")]);
    Fixture f = served();
    NSUInteger subtrees = [[f.client sentFor:@"subtree"] count];
    [(id)f.window.nativeWindow.delegate windowDidBecomeKey:nil];
    assert([[f.client sentFor:@"subtree"] count] == subtrees);   // warm, and nothing since
    fakeNow += 2;
    // A list that changed is fetched again by itself: what may have moved is only frames.
    [PortholeAccessibilityElement applyEvents:@[@{@"event": @"children", @"ref": @"w"}] toMirror:f.mirror];
    [f.client serve];
    subtrees = [[f.client sentFor:@"subtree"] count];
    [(id)f.window.nativeWindow.delegate windowDidBecomeKey:nil];
    assert([[f.client sentFor:@"subtree"] count] == subtrees);
    // One that came back cut short is filled in by warming the window again.
    f.client.answer = ^NSDictionary *(NSDictionary *r) {
        NSMutableDictionary *reply = [[serve(r) mutableCopy] autorelease];
        if ([r[@"op"] isEqual:@"subtree"] && [r[@"limit"] isEqual:@200]) reply[@"truncated"] = @YES;
        return reply;
    };
    [PortholeAccessibilityElement applyEvents:@[@{@"event": @"children", @"ref": @"w"}] toMirror:f.mirror];
    [f.client serve];
    f.client.answer = ^NSDictionary *(NSDictionary *r) { return serve(r); };
    subtrees = [[f.client sentFor:@"subtree"] count];
    [(id)f.window.nativeWindow.delegate windowDidBecomeKey:nil];
    assert([f.client.sent.lastObject isEqual:(@{@"op": @"subtree", @"ref": @"w", @"limit": @2000})]);
    [f.client serve];
    [(id)f.window.nativeWindow.delegate windowDidBecomeKey:nil];   // warm again
    assert([[f.client sentFor:@"subtree"] count] == subtrees + 1);
    printf("  ok test_key_rewarms_only_when_stale\n");
}

// Asking which element has focus is an AppKit request like any other, and counted as one.
static void test_focused_element_question_is_a_request(void) {
    buildApp(@[@"t1"], @[textField(@"t1", @"hello")]);
    Fixture f = served();
    [PortholeAccessibilityElement applyEvents:@[event(@"focus", textField(@"t1", @"hello"))] toMirror:f.mirror];
    NSInteger before = f.client.begins;
    id focused = [PortholeAccessibilityElement focusedElementInView:(id)viewOf(f.window)];
    assert(focused && [[focused ref] isEqual:@"t1"]);
    assert(f.client.begins > before && f.client.depth == 0);
    printf("  ok test_focused_element_question_is_a_request\n");
}

// The app delegate's routing: a report goes to every window, and a focus no window holds goes to
// the key window, which claims it; the focus found at connect time is a focus event, unless one
// has come since.
static void test_reports_reach_their_window_and_unclaimed_focus_the_key_one(void) {
    buildApp(@[@"t1"], @[textField(@"t1", @"hello")]);
    Fixture f = served();
    PortholeWindow *other = newWindow(YES);
    other.accessibilityMirror = f.mirror;
    [f.client serve];
    id field = firstChild(f.window);
    [posted removeAllObjects];
    [PortholeWindow accessibilityChanged:@"t1" what:@"value" inWindows:@[other, f.window] fallback:other];
    assert([postedFor(field) isEqual:@[NSAccessibilityValueChangedNotification]]);
    assert(![other knowsAccessibilityRef:@"t1"]);
    [PortholeWindow accessibilityChanged:@"elsewhere" what:@"focus" inWindows:@[f.window, other] fallback:other];
    assert([other knowsAccessibilityRef:@"elsewhere"] && ![f.window knowsAccessibilityRef:@"elsewhere"]);
    [PortholeWindow accessibilityChanged:@"nowhere" what:@"value" inWindows:@[f.window, other] fallback:other];
    assert(![other knowsAccessibilityRef:@"nowhere"]);
    other.accessibilityMirror = nil;

    PortholeAccessibilityMirror *fresh = [[[PortholeAccessibilityMirror alloc] initWithClient:f.client] autorelease];
    NSDictionary *found = [PortholeWindow accessibilityFocusEventFromReply:@{@"element": textField(@"t1", @"hello")} mirror:fresh];
    assert([found[@"event"] isEqual:@"focus"] && [found[@"ref"] isEqual:@"t1"]);
    assert(![PortholeWindow accessibilityFocusEventFromReply:@{@"element": [NSNull null]} mirror:fresh]);
    assert(![PortholeWindow accessibilityFocusEventFromReply:nil mirror:fresh]);
    [fresh applyEvent:found];
    assert(![PortholeWindow accessibilityFocusEventFromReply:@{@"element": textField(@"t1", @"hello")} mirror:fresh]);
    printf("  ok test_reports_reach_their_window_and_unclaimed_focus_the_key_one\n");
}


// N4: in the seventh run VoiceOver spoke the word so far ("vo", "pro", "prob") on each keystroke
// where the sixth spoke the character. The service tells a keystroke as it did in the sixth run (a
// text then a caret event, each the composer's whole record: the same in a replay at both). What
// changed is what VoiceOver hears after it: it asks where the typed character is (its bounds), the
// box isn't held yet (the text moved), and its arrival was told as a selection change, a second
// AXSelectedTextChanged with the caret where it was, after every keystroke. Each keystroke is now
// its value and its caret, once each, the caret collapsed after the typed character; a box arriving
// is no news.
static void test_each_keystroke_is_told_as_one_value_and_one_caret(void) {
    NSMutableDictionary *composer = textField(@"c1", @"");
    composer[@"role"] = NSAccessibilityTextAreaRole;
    composer[@"atspi_role"] = @"section";
    composer[@"label"] = @"Message";
    composer[@"flat"] = @YES;
    composer[@"caret"] = @0;
    composer[@"length"] = @0;
    composer[@"extents"] = @[@10, @20, @300, @30];
    composer[@"states"] = @[@"editable", @"enabled", @"focusable", @"focused", @"multi line", @"showing"];
    buildApp(@[@"c1"], @[composer]);
    Fixture f = served();
    [PortholeAccessibilityElement applyEvents:@[event(@"focus", composer)] toMirror:f.mirror];
    id field = [viewOf(f.window) accessibilityFocusedUIElement];
    (void)[field accessibilityAttributeValue:NSAccessibilityValueAttribute];   // a reader is on it
    [f.client serve];
    NSString *typed = @"vo probe";
    for (NSUInteger i = 0; i < typed.length; i++) {
        [posted removeAllObjects];
        NSMutableDictionary *record = [[app[@"c1"] mutableCopy] autorelease];
        record[@"value"] = [typed substringToIndex:i + 1];
        record[@"length"] = @(i + 1);
        record[@"caret"] = @(i + 1);
        app[@"c1"] = record;
        [PortholeAccessibilityElement applyEvents:@[event(@"text", record), event(@"caret", record)] toMirror:f.mirror];
        // What VoiceOver asks on hearing it: the caret, the character before it, and where that is.
        NSRange caret = [[field accessibilityAttributeValue:NSAccessibilitySelectedTextRangeAttribute] rangeValue];
        assert(NSEqualRanges(caret, NSMakeRange(i + 1, 0)));
        NSValue *at = [field accessibilityAttributeValue:@"AXRangeForIndex" forParameter:@(i)];
        assert(NSEqualRanges(at.rangeValue, NSMakeRange(i, 1)));
        NSAttributedString *heard = [field accessibilityAttributeValue:@"AXAttributedStringForRange" forParameter:at];
        assert([heard.string isEqualToString:[typed substringWithRange:NSMakeRange(i, 1)]]);
        (void)[field accessibilityAttributeValue:NSAccessibilityBoundsForRangeParameterizedAttribute forParameter:at];
        [f.client serve];   // the service answers what was asked meanwhile
        NSMutableArray *names = [NSMutableArray array];
        for (NSArray *p in posted) [names addObject:p[0] == field ? p[1] : [@"elsewhere " stringByAppendingString:p[1]]];
        if (![names isEqual:(@[NSAccessibilityValueChangedNotification, NSAccessibilitySelectedTextChangedNotification])])
            fprintf(stderr, "  keystroke %lu posted %s\n", (unsigned long)i, names.description.UTF8String);
        assert([names isEqual:(@[NSAccessibilityValueChangedNotification, NSAccessibilitySelectedTextChangedNotification])]);
        assert(NSEqualRanges([[field accessibilityAttributeValue:NSAccessibilitySelectedTextRangeAttribute] rangeValue],
                             NSMakeRange(i + 1, 0)));
    }
    // A text that isn't being typed in still tells a reader when what it asked for arrives.
    assert(f.client.depth == 0);
    printf("  ok test_each_keystroke_is_told_as_one_value_and_one_caret\n");
}

// N5: arrowing over the line break still read nothing in the seventh run. What VoiceOver asks of a
// text area as the caret crosses it (its selected range, then the range, string, attributed string,
// bounds and line of the character there), asked of ours and of an NSTextView holding the same
// text: AppKit's answers are the oracle.
static void test_a_line_break_answers_as_an_nstextview_does(void) {
    NSString *text = @"vo probe 123\nx";
    NSMutableDictionary *composer = textField(@"c1", text);
    composer[@"role"] = NSAccessibilityTextAreaRole;
    composer[@"flat"] = @YES;
    composer[@"caret"] = @12;
    composer[@"extents"] = @[@10, @20, @300, @60];
    composer[@"states"] = @[@"editable", @"enabled", @"focusable", @"focused", @"multi line", @"showing"];
    buildApp(@[@"c1"], @[composer]);
    // The service boxes the break as the right edge of the line's last character, no wider than
    // nothing (Chromium has no box of its own for it); the rest as 10-point characters.
    Fixture f = fixture(NO, ^NSDictionary *(NSDictionary *r) {
        if ([r[@"op"] isEqual:@"range_extents"] && [r[@"start"] isEqual:@12] && [r[@"end"] isEqual:@13])
            return @{@"extents": @[@(10 + 10 * 12), @20, @0, @30]};
        return serve(r);
    });
    [f.client serve];
    id field = firstChild(f.window);
    (void)[field accessibilityAttributeValue:NSAccessibilityValueAttribute];
    [f.client serve];
    NSTextView *oracle = [[[NSTextView alloc] initWithFrame:NSMakeRect(0, 0, 300, 60)] autorelease];
    [oracle setString:text];
    for (NSString *name in @[@"AXStringForRange", @"AXAttributedStringForRange", @"AXRangeForIndex",
                             @"AXBoundsForRange", @"AXLineForIndex", @"AXRangeForLine", @"AXStyleRangeForIndex"]) {
        assert([[oracle accessibilityParameterizedAttributeNames] containsObject:name]);
        assert([[field accessibilityParameterizedAttributeNames] containsObject:name]);
    }
    for (NSNumber *index in @[@11, @12, @13]) {   // "3", the break, "x": arrowing right over it
        NSUInteger i = index.unsignedIntegerValue;
        [oracle setSelectedRange:NSMakeRange(i, 0)];
        assert(NSEqualRanges([[oracle accessibilityAttributeValue:NSAccessibilitySelectedTextRangeAttribute] rangeValue],
                             NSMakeRange(i, 0)));
        NSValue *theirs = [oracle accessibilityAttributeValue:@"AXRangeForIndex" forParameter:index];
        NSValue *ours = [field accessibilityAttributeValue:@"AXRangeForIndex" forParameter:index];
        assert(NSEqualRanges(theirs.rangeValue, ours.rangeValue));
        assert([[oracle accessibilityAttributeValue:@"AXStringForRange" forParameter:theirs]
                   isEqual:[field accessibilityAttributeValue:@"AXStringForRange" forParameter:ours]]);
        assert([[oracle accessibilityAttributeValue:@"AXLineForIndex" forParameter:index]
                   isEqual:[field accessibilityAttributeValue:@"AXLineForIndex" forParameter:index]]);
        NSAttributedString *a = [oracle accessibilityAttributeValue:@"AXAttributedStringForRange" forParameter:theirs];
        NSAttributedString *b = [field accessibilityAttributeValue:@"AXAttributedStringForRange" forParameter:ours];
        assert([a.string isEqualToString:b.string]);
        NSDictionary *as = [a attributesAtIndex:0 effectiveRange:NULL], *bs = [b attributesAtIndex:0 effectiveRange:NULL];
        if (![[NSSet setWithArray:as.allKeys] isEqualToSet:[NSSet setWithArray:bs.allKeys]])
            fprintf(stderr, "  at %lu NSTextView's attributes %s, ours %s\n", (unsigned long)i,
                    as.allKeys.description.UTF8String, bs.allKeys.description.UTF8String);
        assert([[NSSet setWithArray:as.allKeys] isEqualToSet:[NSSet setWithArray:bs.allKeys]]);
        assert([[NSSet setWithArray:[as[@"AXFont"] allKeys]] isEqualToSet:[NSSet setWithArray:[bs[@"AXFont"] allKeys]]]);
        // A box of its own, as wide as there is room for, where NSTextView puts the break: from the
        // end of its line's text to the line's right edge.
        NSRect theirBox = [[oracle accessibilityAttributeValue:@"AXBoundsForRange" forParameter:theirs] rectValue];
        (void)[field accessibilityAttributeValue:@"AXBoundsForRange" forParameter:ours];
        [f.client serve];
        NSValue *box = [field accessibilityAttributeValue:@"AXBoundsForRange" forParameter:ours];
        assert(box && NSWidth(theirBox) > 0 && NSHeight(theirBox) > 0);
        if (!(NSWidth(box.rectValue) > 0 && NSHeight(box.rectValue) > 0))
            fprintf(stderr, "  at %lu NSTextView's box %s, ours %s\n", (unsigned long)i,
                    NSStringFromRect(theirBox).UTF8String, NSStringFromRect(box.rectValue).UTF8String);
        assert(NSWidth(box.rectValue) > 0 && NSHeight(box.rectValue) > 0);
        if (i == 12) {
            NSRect field_ = frameOf(field);
            assert(NSMaxX(box.rectValue) == NSMaxX(field_) && NSWidth(box.rectValue) == 300 - 10 * 12);
        }
    }
    // An empty range: the string is empty, the attributed string none.
    NSValue *empty = [NSValue valueWithRange:NSMakeRange(12, 0)];
    assert([[oracle accessibilityAttributeValue:@"AXStringForRange" forParameter:empty]
               isEqual:[field accessibilityAttributeValue:@"AXStringForRange" forParameter:empty]]);
    assert([oracle accessibilityAttributeValue:@"AXAttributedStringForRange" forParameter:empty] == nil);
    assert([field accessibilityAttributeValue:@"AXAttributedStringForRange" forParameter:empty] == nil);
    assert(f.client.depth == 0);
    printf("  ok test_a_line_break_answers_as_an_nstextview_does\n");
}

int main(void) {
    [NSApplication sharedApplication];
    @autoreleasepool {
        test_frame_translation_tracks_window_moves();
        test_unknown_window_place_answers_no_frame_and_no_hit();
        test_text_field_answers_value_and_settable();
        test_a_set_value_is_sent_as_it_was_set();
        test_password_field_reveals_only_count();
        test_non_bmp_range_conversion();
        test_gone_element_answers_empty();
        test_view_with_no_answer_is_an_empty_group_quickly();
        test_same_ref_same_element();
        test_label_falls_back_to_description_and_buttons_take_titles();
        test_unnamed_buttons_and_focus_stops_take_a_name_from_what_they_hold();
        test_hit_and_focus_find_the_element_under_its_ancestors();
        test_focus_event_posts_notification();
        test_appkit_passes_on_what_an_element_posts();
        test_editable_composer_echoes_typing();
        test_the_parts_of_an_editable_are_its_own();
        test_focus_on_a_qt_combo_box_line_edit_is_the_line_edits();
        test_typing_in_signals_composer_is_heard_on_it();
        test_a_keystroke_that_rebuilds_the_composer_is_told_once();
        test_focus_coming_back_after_a_blur_nobody_took_is_told();
        test_a_line_break_is_a_character_of_its_line();
        test_a_line_break_reads_as_voiceover_asks_for_it();
        test_deleting_a_line_break_is_told_as_a_keystroke();
        test_a_keystroke_told_by_a_part_and_its_region_is_posted_once();
        test_a_part_and_its_region_in_two_paragraphs_are_told_once();
        test_a_state_change_on_a_text_is_told();
        test_each_keystroke_is_told_as_one_value_and_one_caret();
        test_a_line_break_answers_as_an_nstextview_does();
        test_a_passwords_text_is_never_read_attributed();
        test_popup_view_parents_to_owner_window();
        test_attribute_questions_never_send();
        test_unheld_child_answers_group_then_posts_created();
        test_an_element_handed_out_then_ignored_still_says_it_went();
        test_no_element_is_a_web_area();
        test_unknown_questions_answer_nil_and_send_nothing();
        test_every_element_has_a_role_description();
        test_a_landmark_is_kept_and_said_as_webkit_says_it();
        test_a_focused_menu_says_it_opened_and_which_item_is_selected();
        test_appkit_names_an_element_by_identity_not_its_place();
        test_pointless_wrappers_are_ignored_the_appkit_way();
        test_children_and_their_places_are_kept();
        test_a_voiceover_move_in_signal_is_cheap();
        test_a_hit_in_signal_lands_on_what_is_under_the_point();
        test_tables_and_lists_answer_their_rows();
        test_rows_under_a_row_group_are_the_table_rows();
        test_a_row_is_selected_by_what_it_holds();
        test_a_list_item_stays_its_lists_row();
        test_a_tree_without_rows_stays_a_group_of_cells();
        test_a_trees_role_fetches_none_of_its_cells();
        test_a_group_with_text_lists_its_text_attributes();
        test_a_wrapper_held_at_last_is_a_layout_change();
        test_dimmed_only_when_the_app_says_insensitive();
        test_only_controls_read_dimmed();
        test_press_returns_at_once_and_sends();
        test_a_press_inside_or_around_a_pressable_presses_it();
        test_a_press_never_lands_on_a_clickable_container();
        test_check_uncheck_and_select_activate();
        test_action_on_provisional_waits_for_confirm();
        test_press_in_a_second_window_acts_on_its_own_node();
        test_confirm_after_the_live_node_has_an_element_leaves_one();
        test_confirm_after_the_warm_up_adds_no_hidden_child();
        test_an_element_goes_detached_before_it_says_so();
        test_saved_structure_and_warm_up_are_asked_together();
        test_reset_drops_an_action_held_on_a_saved_node();
        test_focused_text_prefetched_on_focus();
        test_string_for_range_from_held_text();
        test_window_move_refreshes_frames();
        test_events_without_asking_send_nothing();
        test_one_layout_changed_per_refresh();
        test_reattach_throttled();
        test_window_the_app_shows_late_is_found_soon();
        test_key_rewarms_only_when_stale();
        test_focused_element_question_is_a_request();
        test_reports_reach_their_window_and_unclaimed_focus_the_key_one();
    }
    printf("test_accessibility_element: OK\n");
    return 0;
}
