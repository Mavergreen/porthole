// The outside reader (porthole-a11y-reader): a Porthole window read as VoiceOver reads it, through
// the AX API, gives the same string-free snapshot as the window's own inside one.
//
// With no argument: the reader's walk over an asker that answers from the in-process window as the
// AX API would (positions from the top left), so the reduction, the walk, finding the group, the
// Linux wait and the check attributes are tested on any runner. With "live": the reader through the
// real AX API, against this process's own window; exits 77 (skipped) when this process may not use
// accessibility (System Preferences › Security & Privacy › Accessibility).
#import "support/a11y_fixture.h"
#import "PortholeAccessibilityReader.h"
#import "PortholeAccessibilityReduction.h"
#import "PortholeAccessibilityWalk.h"
#import <ApplicationServices/ApplicationServices.h>

// The application element: its windows and menu bar.
@interface FakeApplication : NSObject
@property(retain) NSArray *windows;
@property(retain) id focused;
@property(retain) id menuBar;
@end
@implementation FakeApplication
- (void)dealloc { [_windows release]; [_focused release]; [_menuBar release]; [super dealloc]; }
- (NSArray *)accessibilityAttributeNames {
    return @[NSAccessibilityRoleAttribute, NSAccessibilityWindowsAttribute, NSAccessibilityFocusedUIElementAttribute,
             NSAccessibilityMenuBarAttribute];
}
- (id)accessibilityAttributeValue:(NSString *)attribute {
    if ([attribute isEqual:NSAccessibilityRoleAttribute]) return NSAccessibilityApplicationRole;
    if ([attribute isEqual:NSAccessibilityWindowsAttribute]) return _windows ?: @[];
    if ([attribute isEqual:NSAccessibilityFocusedUIElementAttribute]) return _focused;
    if ([attribute isEqual:NSAccessibilityMenuBarAttribute]) return _menuBar;
    return nil;
}
@end

@interface FakeMenuBarElement : NSObject
@property(copy) NSString *role, *title, *ref;
@property(retain) NSArray *children, *actions;
@property(assign) BOOL enabled;
@property(assign) NSUInteger pressed;
@property(assign) BOOL refuses;   // AXPress answers NO, and opens nothing
@end
@implementation FakeMenuBarElement
- (instancetype)init {
    if ((self = [super init])) _enabled = YES;
    return self;
}
- (void)dealloc { [_role release]; [_title release]; [_ref release]; [_children release]; [_actions release]; [super dealloc]; }
- (NSArray *)accessibilityAttributeNames {
    return @[NSAccessibilityRoleAttribute, NSAccessibilityTitleAttribute, NSAccessibilityEnabledAttribute,
             NSAccessibilityChildrenAttribute, @"PortholeRef"];
}
- (id)accessibilityAttributeValue:(NSString *)attribute {
    if ([attribute isEqual:NSAccessibilityRoleAttribute]) return _role;
    if ([attribute isEqual:NSAccessibilityTitleAttribute]) return _title;
    if ([attribute isEqual:NSAccessibilityEnabledAttribute]) return @(_enabled);
    if ([attribute isEqual:NSAccessibilityChildrenAttribute]) return _children ?: @[];
    if ([attribute isEqual:@"PortholeRef"]) return _ref;
    return nil;
}
- (BOOL)accessibilityIsAttributeSettable:(NSString *)attribute { (void)attribute; return NO; }
- (NSArray *)accessibilityActionNames { return _actions ?: @[]; }
- (void)accessibilityPerformAction:(NSString *)action {
    if ([action isEqual:NSAccessibilityPressAction]) _pressed++;
}
@end

// Answers as the AX API would, from in-process elements: positions from the top left; waiting
// serves the fake service and moves the fake clock on.
@interface InProcessAsker : NSObject <PortholeReaderAsking>
@property(assign) FakeClient *client;
@property(readonly) NSTimeInterval waited;
// How long each element's names take to come, the service answering meanwhile (a slow walk).
@property(assign) NSTimeInterval walkCost;
@end
@implementation InProcessAsker
- (NSArray *)attributeNamesOf:(id)element {
    if (_walkCost) {
        fakeNow += _walkCost;
        [_client serveWith:^NSDictionary *(NSDictionary *r) { return serve(r); }];
    }
    return [element accessibilityAttributeNames];
}
- (id)valueOf:(id)element attribute:(NSString *)attribute {
    id answer = nil;
    @try {
        answer = [element accessibilityAttributeValue:attribute];
    } @catch (NSException *unsupported) {   // the AX API answers an error instead
        return nil;
    }
    if ([attribute isEqual:NSAccessibilityPositionAttribute] && answer) {
        NSSize size = [[element accessibilityAttributeValue:NSAccessibilitySizeAttribute] sizeValue];
        answer = [NSValue valueWithPoint:PortholeAccessibilityTopLeft([answer pointValue], size)];
    }
    return answer;
}
- (NSArray *)valuesOf:(id)element attributes:(NSArray *)attributes {
    NSMutableArray *values = [NSMutableArray array];
    for (NSString *a in attributes) [values addObject:[self valueOf:element attribute:a] ?: [NSNull null]];
    return values;
}
- (BOOL)isSettable:(NSString *)attribute of:(id)element { return [element accessibilityIsAttributeSettable:attribute]; }
- (NSArray *)actionNamesOf:(id)element {
    return [element respondsToSelector:@selector(accessibilityActionNames)] ? [element accessibilityActionNames] : @[];
}
- (BOOL)setValue:(id)value attribute:(NSString *)attribute of:(id)element {
    if (![element accessibilityIsAttributeSettable:attribute]) return NO;
    [element accessibilitySetValue:value forAttribute:attribute];
    return YES;
}
- (BOOL)performAction:(NSString *)action of:(id)element {
    if (![element respondsToSelector:@selector(accessibilityPerformAction:)]) return NO;
    if ([element isKindOfClass:[FakeMenuBarElement class]] && [element refuses]) return NO;
    [element accessibilityPerformAction:action];
    return YES;
}
- (NSUInteger)timeouts { return 0; }
- (NSTimeInterval)now { return fakeNow; }
- (void)pause:(NSTimeInterval)seconds {
    fakeNow += seconds;
    _waited += seconds;
    [_client serveWith:^NSDictionary *(NSDictionary *r) { return serve(r); }];
}
@end

static NSDictionary *linuxNode(void) {
    return @{@"ref": W, @"path": @"", @"role": @"frame", @"subrole": [NSNull null], @"named": @YES, @"states": @[],
             @"actions": @[], @"frame": [NSNull null], @"attrs": @[], @"text": [NSNull null], @"children": @[]};
}

static FakeApplication *applicationOf(Fixture f) {
    FakeApplication *app = [[[FakeApplication alloc] init] autorelease];
    app.windows = @[f.window.nativeWindow];
    return app;
}

static InProcessAsker *askerFor(Fixture f) {
    InProcessAsker *asker = [[[InProcessAsker alloc] init] autorelease];
    asker.client = f.client;
    return asker;
}

// Each node's path, ref and role, in order.
static void shapeOf(NSDictionary *n, NSMutableArray *into) {
    [into addObject:@[n[@"path"], n[@"ref"], n[@"role"]]];
    for (NSDictionary *c in n[@"children"]) shapeOf(c, into);
}
static NSArray *shape(NSDictionary *n) {
    NSMutableArray *s = [NSMutableArray array];
    shapeOf(n, s);
    return s;
}

static void test_the_outside_snapshot_is_the_inside_one(void) {
    buildForm();
    linuxSnapshot = @{@"snapshot": linuxNode()};
    Fixture f = served();
    NSDictionary *dump = PortholeReaderDump(applicationOf(f), askerFor(f));
    assert([dump[@"windows"] count] == 1);
    NSDictionary *w = dump[@"windows"][0];
    assert([[NSSet setWithArray:[w allKeys]] isEqual:([NSSet setWithArray:@[@"title_present", @"outside", @"inside", @"linux", @"partial"]])]);
    NSDictionary *outside = w[@"outside"], *inside = w[@"inside"];
    assertStringFree(outside, vocabulary());
    assert([outside[@"ref"] isEqual:W] && [outside[@"role"] isEqual:@"AXGroup"]);
    assert([find(outside, R(@"pw"))[@"text"] isEqual:(@{@"length": @6, @"selection": [NSNull null], @"lines": [NSNull null]})]);
    assert([shape(outside) count] == 7);   // the group, a button, a list and its 3 rows, a password field
    assert([shape(outside) isEqual:shape(inside)]);
    assert([outside isEqual:inside]);   // the same answers, reduced the same way
    assert([w[@"linux"] isEqual:linuxNode()] && [w[@"partial"] isEqual:@NO] && [w[@"title_present"] isEqual:@YES]);
    NSString *json = [[[NSString alloc] initWithData:[NSJSONSerialization dataWithJSONObject:dump options:0 error:NULL]
                                            encoding:NSUTF8StringEncoding] autorelease];
    for (NSString *content in @[@"Send", @"Contacts", @"Alice", @"Bob", @"Carol", @"Password", @"Sign In", @"Email"])
        assert([json rangeOfString:content].location == NSNotFound);
    printf("  ok test_the_outside_snapshot_is_the_inside_one\n");
}

static void test_the_group_is_found_from_the_focused_element_too(void) {
    buildForm();
    linuxSnapshot = @{@"snapshot": linuxNode()};
    Fixture f = served();
    FakeApplication *app = [[[FakeApplication alloc] init] autorelease];
    app.focused = child(f, 1);   // the list: its parent is the group
    NSArray *groups = PortholeReaderGroups(app, askerFor(f));
    assert(groups.count == 1 && groups[0] == f.view);
    printf("  ok test_the_group_is_found_from_the_focused_element_too\n");
}

static void test_the_linux_snapshot_is_waited_for_10_seconds(void) {
    buildForm();
    linuxSnapshot = nil;   // the service never answers in time
    Fixture f = served();
    InProcessAsker *asker = askerFor(f);
    NSDictionary *w = PortholeReaderDump(applicationOf(f), asker)[@"windows"][0];
    assert(w[@"linux"] == [NSNull null] && [w[@"outside"] isKindOfClass:[NSDictionary class]] && [w[@"partial"] isEqual:@YES]);
    assert(asker.waited >= 10 && asker.waited < 10.5);
    // A snapshot the service cut short makes the window's partial.
    linuxSnapshot = @{@"snapshot": linuxNode(), @"partial": @YES};
    f = served();
    asker = askerFor(f);
    w = PortholeReaderDump(applicationOf(f), asker)[@"windows"][0];
    assert([w[@"linux"] isEqual:linuxNode()] && [w[@"partial"] isEqual:@YES]);
    assert(asker.waited > 0 && asker.waited < 1);
    printf("  ok test_the_linux_snapshot_is_waited_for_10_seconds\n");
}

// The 10 s wait starts once the walks are done: a walk slower than that still gets the snapshot the
// service answered meanwhile; one never answered is null, and the window partial.
static void test_a_slow_walk_still_gets_the_linux_snapshot(void) {
    buildForm();
    linuxSnapshot = @{@"snapshot": linuxNode()};
    Fixture f = served();
    InProcessAsker *asker = askerFor(f);
    asker.walkCost = 3;   // 7 elements and more: well past 10 s
    NSTimeInterval from = fakeNow;
    NSDictionary *w = PortholeReaderDump(applicationOf(f), asker)[@"windows"][0];
    assert(fakeNow - from > 10);
    assert([w[@"linux"] isEqual:linuxNode()] && [w[@"partial"] isEqual:@NO]);
    linuxSnapshot = nil;
    f = served();
    asker = askerFor(f);
    asker.walkCost = 3;
    w = PortholeReaderDump(applicationOf(f), asker)[@"windows"][0];
    assert(w[@"linux"] == [NSNull null] && [w[@"partial"] isEqual:@YES]);
    assert(asker.waited >= 10 && asker.waited < 10.5);   // waited the full 10 s after the walk
    printf("  ok test_a_slow_walk_still_gets_the_linux_snapshot\n");
}

// How far the window has drawn, cheaply, for `porthole check-a11y` to wait until it stops changing:
// the elements below every group, as the outside snapshot holds them, and whether any window's Linux
// snapshot is still pending. Asked once each: nothing is waited for.
static void test_settle_counts_the_outside_elements_and_says_whether_linux_is_pending(void) {
    buildForm();
    linuxSnapshot = @{@"snapshot": linuxNode()};
    Fixture f = served();
    InProcessAsker *asker = askerFor(f);
    NSDictionary *s = PortholeReaderSettle(applicationOf(f), asker);
    assert([[NSSet setWithArray:[s allKeys]] isEqual:([NSSet setWithArray:@[@"windows", @"elements", @"linux"]])]);
    assert([s[@"windows"] isEqual:@1] && [s[@"elements"] isEqual:@6]);   // a button, a list and its 3 rows, a password field
    assert([s[@"linux"] isEqual:@"pending"] && asker.waited == 0);        // first asked: the viewer fetches it
    [asker pause:0.25];
    s = PortholeReaderSettle(applicationOf(f), asker);
    assert([s[@"linux"] isEqual:@"ready"] && [s[@"elements"] isEqual:@6]);
    linuxSnapshot = nil;   // a service that never answers
    f = served();
    asker = askerFor(f);
    [asker pause:0.25];
    assert([PortholeReaderSettle(applicationOf(f), asker)[@"linux"] isEqual:@"pending"]);
    FakeApplication *none = [[[FakeApplication alloc] init] autorelease];
    assert(PortholeReaderSettle(none, asker) == nil);
    printf("  ok test_settle_counts_the_outside_elements_and_says_whether_linux_is_pending\n");
}

static void test_an_app_with_no_porthole_window_is_said_so(void) {
    buildForm();
    Fixture f = served();
    FakeApplication *app = [[[FakeApplication alloc] init] autorelease];
    NSWindow *plain = [[[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 10, 10) styleMask:NSTitledWindowMask
                                                     backing:NSBackingStoreBuffered defer:YES] autorelease];
    app.windows = @[plain];
    app.focused = plain.contentView;
    assert(PortholeReaderDump(app, askerFor(f)) == nil);
    assert(PortholeReaderLog(app, askerFor(f)) == nil);
    assert(PortholeReaderSetMode(app, askerFor(f), @"observe") == 0);
    printf("  ok test_an_app_with_no_porthole_window_is_said_so\n");
}

static void test_mode_and_log_go_through_the_group(void) {
    NSMutableDictionary *send = node(@"send", @"AXButton", @"Send", @[]);
    send[@"actions"] = @[@"click"];
    buildApp(@[@"send", @"t"], @[send, text(@"t", @"hello")]);
    Fixture f = served();
    FakeApplication *app = applicationOf(f);
    assert(PortholeReaderSetMode(app, askerFor(f), @"observe") == 1);
    assert([[f.view accessibilityAttributeValue:@"PortholeCheckMode"] isEqual:@"observe"]);
    (void)[child(f, 1) accessibilityAttributeValue:NSAccessibilityValueAttribute];
    [child(f, 0) accessibilityPerformAction:NSAccessibilityPressAction];
    NSDictionary *log = PortholeReaderLog(app, askerFor(f));
    assert([log[@"log"] count] == 2 && [log[@"log"][0][@"q"] isEqual:@"AXValue"]);
    assert([log[@"stats"][@"refused"] isEqual:@1]);
    assert([[log[@"stats"] allKeys] containsObject:@"refused"]);
    assert(PortholeReaderSetMode(app, askerFor(f), @"off") == 1);
    assert([[f.view accessibilityAttributeValue:@"PortholeCheckMode"] isEqual:@"off"]);
    printf("  ok test_mode_and_log_go_through_the_group\n");
}

// `porthole check-a11y --record`: each window's held records and its size, as they are (the
// container scrambles them before anything is written).
static void test_record_reads_each_windows_records_and_size(void) {
    buildForm();
    Fixture f = served();
    NSDictionary *recorded = PortholeReaderRecord(applicationOf(f), askerFor(f));
    assert([recorded[@"windows"] count] == 1);
    NSDictionary *w = recorded[@"windows"][0];
    assert([w[@"window"] isEqual:(@{@"size": @[@800, @600]})]);
    assert([w[@"records"] count] == 7 && [w[@"records"][0][@"ref"] isEqual:W]);
    assert([w[@"records"][1][@"label"] isEqual:@"Send"]);
    FakeApplication *none = [[[FakeApplication alloc] init] autorelease];
    assert(PortholeReaderRecord(none, askerFor(f)) == nil);
    printf("  ok test_record_reads_each_windows_records_and_size\n");
}

static void test_ax_values_become_foundation_values(void) {
    CGPoint p = CGPointMake(3, 4);
    CGSize s = CGSizeMake(5, 6);
    CFRange none = CFRangeMake(kCFNotFound, 0), some = CFRangeMake(2, 3);
    AXError error = kAXErrorNoValue;
    AXValueRef point = AXValueCreate(kAXValueCGPointType, &p), size = AXValueCreate(kAXValueCGSizeType, &s);
    AXValueRef r1 = AXValueCreate(kAXValueCFRangeType, &none), r2 = AXValueCreate(kAXValueCFRangeType, &some);
    AXValueRef err = AXValueCreate(kAXValueAXErrorType, &error);
    assert(NSEqualPoints([PortholeReaderFoundationValue(point) pointValue], NSMakePoint(3, 4)));
    assert(NSEqualSizes([PortholeReaderFoundationValue(size) sizeValue], NSMakeSize(5, 6)));
    assert([PortholeReaderFoundationValue(r1) rangeValue].location == NSNotFound);
    assert(NSEqualRanges([PortholeReaderFoundationValue(r2) rangeValue], NSMakeRange(2, 3)));
    assert(PortholeReaderFoundationValue(err) == nil);
    assert([PortholeReaderFoundationValue((CFTypeRef)@"AXButton") isEqual:@"AXButton"]);
    NSArray *mixed = PortholeReaderFoundationValue((CFTypeRef)@[(id)point, (id)err, @YES]);
    assert(mixed.count == 2 && [mixed[1] isEqual:@YES]);
    CFRelease(point); CFRelease(size); CFRelease(r1); CFRelease(r2); CFRelease(err);
    printf("  ok test_ax_values_become_foundation_values\n");
}

// A tree of plain elements: each answers its role and its children.
@interface TreeElement : NSObject
@property(retain) NSArray *kids;
@end
@implementation TreeElement
- (void)dealloc { [_kids release]; [super dealloc]; }
- (NSArray *)accessibilityAttributeNames { return @[NSAccessibilityRoleAttribute, NSAccessibilityChildrenAttribute]; }
- (id)accessibilityAttributeValue:(NSString *)a {
    if ([a isEqual:NSAccessibilityRoleAttribute]) return NSAccessibilityGroupRole;
    if ([a isEqual:NSAccessibilityChildrenAttribute]) return _kids ?: @[];
    return nil;
}
- (BOOL)accessibilityIsAttributeSettable:(NSString *)a { (void)a; return NO; }
@end

static TreeElement *tree(int depth) {
    TreeElement *e = [[[TreeElement alloc] init] autorelease];
    if (depth) e.kids = @[tree(depth - 1), tree(depth - 1), tree(depth - 1)];
    return e;
}

// A walk cut short keeps what it read, in order, so every kept node keeps its path.
static void test_a_walk_cut_short_keeps_every_path(void) {
    TreeElement *root = tree(2);
    BOOL cut = NO;
    __block int asked = 0;
    NSDictionary *n = PortholeAccessibilityWalk(root, NSPointerFunctionsObjectPointerPersonality, 100,
        ^NSArray *(NSMutableDictionary *node, id element) {
            return PortholeAccessibilityFillNode(node, [element accessibilityAttributeNames],
                ^id(NSString *a) { return [element accessibilityAttributeValue:a]; }, ^BOOL(NSString *a) { (void)a; return NO; }, @[]);
        },
        ^BOOL { return ++asked > 5; }, &cut);
    assert(cut);
    NSMutableArray *paths = [NSMutableArray array];
    for (NSArray *s in shape(n)) [paths addObject:s[0]];
    assert([paths isEqual:(@[@"", @"0", @"0/0", @"0/1", @"0/2"])]);
    PortholeAccessibilityWalk(root, NSPointerFunctionsObjectPointerPersonality, 100,
        ^NSArray *(NSMutableDictionary *node, id element) { node[@"role"] = @"AXGroup"; return [element accessibilityAttributeValue:NSAccessibilityChildrenAttribute]; },
        nil, &cut);
    assert(!cut);
    assert(PortholeAccessibilityWalk(root, NSPointerFunctionsObjectPointerPersonality, 100,
        ^NSArray *(NSMutableDictionary *node, id element) { (void)node; (void)element; return @[]; }, ^BOOL { return YES; }, &cut) == nil);
    printf("  ok test_a_walk_cut_short_keeps_every_path\n");
}

#pragma mark The VoiceOver walk

static NSAppleEventDescriptor *look(SInt32 length, BOOL changed, NSRect r, BOOL took);

// VoiceOver and the Mac as the walk drives them: records each call, and moves a cursor through
// `tree` ({"e": element, "kids": [...]}) as VoiceOver would: right along a row (nowhere at its end),
// into an item with kids, out to the item interacted with. It starts before the first top item.
// After each move onMove runs (VoiceOver asking what it landed on); a look answers the item's frame
// and phrase length. Slow: every call takes as long as it may. A VoiceOver it starts answers no
// AppleScript for `answersAfter` seconds (as the real one, freshly launched, times out every
// AppleEvent until it has settled); it notes when the walk first probed it.
@interface FakeVoiceOver : NSObject <PortholeVoiceOverDriving>
@property(assign) BOOL locked, allowed, running, slow, mute;
@property(assign) NSTimeInterval answersAfter;
@property(readonly) NSTimeInterval startedAt, firstProbeAt;
@property(retain) id follows;
@property(retain) NSNumber *front;
@property(retain) NSArray *tree;
@property(retain) NSDictionary *frames;   // element pointer -> NSValue of a rect
@property(readonly) NSMutableArray *calls, *scripts;
@property(readonly) NSUInteger moves;
@property(copy) void (^onMove)(NSUInteger n, id element);
@property(copy) NSInteger (^lengthOf)(id element);
@property(copy) NSInteger (^lengthForAct)(NSString *call, NSUInteger index);
@property(copy) void (^onStart)(void);
@property(assign) double cpu;
@property(copy) NSString *dieAt;          // from the first call of this kind on, nothing answers
@property(retain) NSNumber *frontOnPress; // a press brings this app to the front
// Calls ("look#3": the third look) answered only after their timeout (-1712), done all the same; and
// one after which VoiceOver's process is gone.
@property(retain) NSArray *timeOuts;
@property(copy) NSString *goneAt;
// VoiceOver's last phrase after a call, as an opaque token; by default one for each element and act.
@property(copy) id (^phraseOf)(NSString *lastCall, id element, NSUInteger actIndex);
@property(readonly) NSMutableArray *lookTimeouts;   // each look's timeout, in seconds
@property(assign) BOOL unbounded;   // its cursor has no bounds: a look answers them as missing value
@property(readonly) NSMutableArray *lookSettles;   // each look's settle, in milliseconds
@property(retain) NSArray *untaken;   // looks ("look#3") whose marker VoiceOver never took
// After a call ("keystroke#2"), this app is in front; and, stuck, activating the walk's app no longer takes.
@property(retain) NSDictionary *frontOnCall;
@property(assign) BOOL frontStuck;
@end
@implementation FakeVoiceOver {
    NSMutableArray *_rows, *_at;   // the rows interacted into, and the index in each
    NSString *_lastCall;
    NSUInteger _actIndex;
    BOOL _dead, _stolen;
    NSMutableDictionary *_counts;
}
- (instancetype)init {
    if ((self = [super init])) {
        _calls = [[NSMutableArray alloc] init];
        _scripts = [[NSMutableArray alloc] init];
        _lookTimeouts = [[NSMutableArray alloc] init];
        _lookSettles = [[NSMutableArray alloc] init];
        _counts = [[NSMutableDictionary alloc] init];
        _rows = [[NSMutableArray alloc] init];
        _at = [[NSMutableArray alloc] init];
        _allowed = YES;
        _front = [@77 retain];
        _firstProbeAt = -1;
    }
    return self;
}
- (void)dealloc {
    [_follows release]; [_front release]; [_tree release]; [_frames release]; [_calls release]; [_scripts release];
    [_rows release]; [_at release]; [_lastCall release]; [_onMove release]; [_lengthOf release]; [_lengthForAct release]; [_onStart release];
    [_dieAt release]; [_frontOnPress release];
    [_timeOuts release]; [_goneAt release]; [_phraseOf release]; [_lookTimeouts release]; [_counts release];
    [_lookSettles release]; [_untaken release]; [_frontOnCall release];
    [super dealloc];
}
- (BOOL)screenLocked { return _locked; }
- (BOOL)appleScriptAllowed { return _allowed; }
- (BOOL)voiceOverRunning { return _running; }
- (BOOL)setVoiceOverRunning:(BOOL)running within:(NSTimeInterval)seconds {
    [_calls addObject:running ? @"vo on" : @"vo off"];
    if (_slow) fakeNow += running ? 3 * seconds : 2 * seconds + 2;   // as long as the real one may take
    if (running && !_running) {
        _startedAt = fakeNow;
        _firstProbeAt = -1;
    }
    _running = running;
    if (running) {
        [_rows setArray:@[_tree ?: @[]]];
        [_at setArray:@[@(-1)]];
        if (_onStart) _onStart();
    }
    return YES;
}
- (id)followsFocus { return _follows; }
- (BOOL)setFollowsFocus:(id)value {
    [_calls addObject:[NSString stringWithFormat:@"follows %@", value ?: @"unset"]];
    self.follows = value;
    return YES;
}
- (NSNumber *)frontmost { return _front; }
- (void)activate:(NSNumber *)pid {
    [_calls addObject:[NSString stringWithFormat:@"activate %@", pid]];
    if (!(_frontStuck && _stolen)) self.front = pid;
}
- (NSDictionary *)item {
    NSInteger i = [[_at lastObject] integerValue];
    return i < 0 ? nil : [_rows lastObject][(NSUInteger)i];
}
- (NSAppleEventDescriptor *)run:(NSString *)source error:(NSInteger *)error {
    [_scripts addObject:source];
    NSString *call = [source isEqual:PortholeWalkProbeScript] ? @"probe"
                   : [source isEqual:PortholeWalkMoveScript] ? @"move" : [source isEqual:PortholeWalkIntoScript] ? @"into"
                   : [source isEqual:PortholeWalkOutScript] ? @"out"
                   : [source rangeOfString:@"perform action"].location != NSNotFound ? @"perform"
                   : [source rangeOfString:@"keystroke"].location != NSNotFound ? @"keystroke"
                   : [source rangeOfString:@"key code 48"].location != NSNotFound ? @"tab"
                   : [source rangeOfString:@"key code 53"].location != NSNotFound ? @"escape"
                   : [source rangeOfString:@"key code"].location != NSNotFound ? @"keycode"
                   : @"script";
    NSScanner *scan = [NSScanner scannerWithString:source];
    NSInteger timeout = 0;
    if (!([scan scanString:@"with timeout of" intoString:NULL] && [scan scanInteger:&timeout])) timeout = 0;
    return [self answer:call within:timeout error:error];
}
- (NSAppleEventDescriptor *)call:(NSString *)handler of:(NSString *)source with:(NSArray *)arguments error:(NSInteger *)error {
    assert([handler isEqual:@"look"] && [source isEqual:PortholeWalkLookScript] && arguments.count == 2);
    [_lookTimeouts addObject:arguments[0]];
    [_lookSettles addObject:arguments[1]];
    return [self answer:@"look" within:[arguments[0] integerValue] error:error];
}
- (void)forget:(NSString *)source {
    assert([source isEqual:PortholeWalkLookScript]);
    [_calls addObject:@"forget"];
}
- (NSAppleEventDescriptor *)answer:(NSString *)call within:(NSInteger)timeout error:(NSInteger *)error {
    if (error) *error = 0;
    [_calls addObject:call];
    NSUInteger nth = [_counts[call] unsignedIntegerValue] + 1;
    _counts[call] = @(nth);
    NSString *which = [NSString stringWithFormat:@"%@#%lu", call, (unsigned long)nth];
    if ([call isEqual:@"probe"] && _firstProbeAt < 0) _firstProbeAt = fakeNow;
    if (_dieAt && [call isEqual:_dieAt]) _dead = YES;
    if (_dead) { if (error) *error = -609; return nil; }
    if (_running && fakeNow < _startedAt + _answersAfter) {   // not settled yet: it times out
        fakeNow += timeout;
        if (error) *error = -1712;
        return nil;
    }
    if ([_goneAt isEqual:which]) _running = NO;   // its process gone, the AppleEvent unanswered
    BOOL late = [_timeOuts containsObject:which] || [_goneAt isEqual:which];
    if ([call isEqual:@"probe"]) return [NSAppleEventDescriptor nullDescriptor];
    if ([call isEqual:@"perform"] && _frontOnPress) self.front = _frontOnPress;
    if (_frontOnCall[which]) { self.front = _frontOnCall[which]; _stolen = YES; }
    NSAppleEventDescriptor *answer = nil;
    if ([call isEqual:@"look"]) {
        if (late) {   // the phrase is never compared: the look's AppleScript stopped before it
            fakeNow += timeout;
            if (error) *error = -1712;
            return nil;
        }
        NSDictionary *item = [self item];
        if (_mute) { if (error) *error = -10000; return nil; }
        NSRect r = item ? [_frames[[NSValue valueWithPointer:item[@"e"]]] rectValue] : NSZeroRect;
        NSInteger len = item ? (_lengthOf ? _lengthOf(item[@"e"]) : 9) : 9;
        BOOL acted = _lastCall && ![@[@"move", @"into", @"out"] containsObject:_lastCall];
        if (_lengthForAct && acted) len = _lengthForAct(_lastCall, _actIndex);
        // What VoiceOver said since the look before (nil: nothing). Each look leaves the marker as its
        // last phrase, so whatever it said, the same again included, is told from nothing said.
        id phrase = _phraseOf ? _phraseOf(_lastCall, item[@"e"], _actIndex)
                              : [NSString stringWithFormat:@"%p/%@/%lu", item[@"e"], _lastCall, (unsigned long)(acted ? _actIndex : 0)];
        BOOL changed = phrase != nil;
        answer = look((SInt32)len, changed, r, ![_untaken containsObject:which]);
        if (_unbounded) [answer insertDescriptor:[NSAppleEventDescriptor descriptorWithTypeCode:'msng'] atIndex:3];
    } else if (![call isEqual:@"script"]) {
        NSInteger i = [[_at lastObject] integerValue];
        if ([call isEqual:@"move"] && i + 1 < (NSInteger)[[_rows lastObject] count]) [_at replaceObjectAtIndex:_at.count - 1 withObject:@(i + 1)];
        if ([call isEqual:@"into"] && [[self item][@"kids"] count]) { [_rows addObject:[self item][@"kids"]]; [_at addObject:@0]; }
        if ([call isEqual:@"out"] && _rows.count > 1) { [_rows removeLastObject]; [_at removeLastObject]; }
        if ([@[@"move", @"into", @"out"] containsObject:call]) {
            _moves++;
            if (_onMove) _onMove(_moves, [self item][@"e"]);
        } else {
            _actIndex++;
        }
        [_lastCall release];
        _lastCall = [call copy];
        answer = [NSAppleEventDescriptor nullDescriptor];
        if (late) {   // done, but answered too late
            fakeNow += timeout;
            if (error) *error = -1712;
            return nil;
        }
    }
    if (_slow) fakeNow += timeout;   // as long as its own timeout allows
    return answer;
}
- (double)cpuMillisecondsOf:(pid_t)pid { (void)pid; return _cpu; }
@end

// What a look answers: {length of the last phrase, whether it changed since the look before, {x1, y1, x2, y2},
// whether VoiceOver took its marker}.
static NSAppleEventDescriptor *look(SInt32 length, BOOL changed, NSRect r, BOOL took) {
    NSAppleEventDescriptor *bounds = [NSAppleEventDescriptor listDescriptor];
    double edges[4] = {NSMinX(r), NSMinY(r), NSMaxX(r), NSMaxY(r)};
    for (int i = 0; i < 4; i++) [bounds insertDescriptor:[NSAppleEventDescriptor descriptorWithInt32:(SInt32)edges[i]] atIndex:i + 1];
    NSAppleEventDescriptor *list = [NSAppleEventDescriptor listDescriptor];
    [list insertDescriptor:[NSAppleEventDescriptor descriptorWithInt32:length] atIndex:1];
    [list insertDescriptor:[NSAppleEventDescriptor descriptorWithBoolean:changed] atIndex:2];
    [list insertDescriptor:bounds atIndex:3];
    [list insertDescriptor:[NSAppleEventDescriptor descriptorWithBoolean:took] atIndex:4];
    return list;
}

// A button, a group holding a button (exactly as big as the group) and a text field, and a button.
static Fixture walkable(void) {
    NSMutableDictionary *send = node(@"send", @"AXButton", @"Send", @[]), *cancel = node(@"cancel", @"AXButton", @"Cancel", @[]);
    NSMutableDictionary *g = node(@"g", @"AXGroup", @"Tools", @[@"a", @"b"]), *a = node(@"a", @"AXButton", @"Attach", @[]);
    NSMutableDictionary *b = text(@"b", @"hello");
    send[@"extents"] = @[@10, @20, @100, @30];
    g[@"extents"] = @[@10, @60, @300, @80];
    a[@"extents"] = @[@10, @60, @300, @80];
    b[@"extents"] = @[@20, @100, @100, @30];
    cancel[@"extents"] = @[@10, @160, @100, @30];
    buildApp(@[@"send", @"g", @"cancel"], @[send, g, a, b, cancel]);
    return served();
}

static NSDictionary *voLeaf(id e) { return @{@"e": e, @"kids": @[]}; }
static NSDictionary *voNode(id e, NSArray *kids) { return @{@"e": e, @"kids": kids}; }

static FakeVoiceOver *voiceOverWith(NSArray *tree, NSArray *elements, InProcessAsker *asker) {
    FakeVoiceOver *vo = [[[FakeVoiceOver alloc] init] autorelease];
    vo.tree = tree;
    NSMutableDictionary *frames = [NSMutableDictionary dictionary];
    for (id e in elements) {
        NSPoint p = [[asker valueOf:e attribute:NSAccessibilityPositionAttribute] pointValue];
        NSSize s = [[asker valueOf:e attribute:NSAccessibilitySizeAttribute] sizeValue];
        frames[[NSValue valueWithPointer:e]] = [NSValue valueWithRect:NSMakeRect(p.x, p.y, s.width, s.height)];
    }
    vo.frames = frames;
    __block FakeVoiceOver *fake = vo;   // unretained: it owns the blocks
    id first = elements[0];
    vo.onStart = ^{ (void)[first accessibilityAttributeValue:NSAccessibilityRoleAttribute]; fakeNow += 0.5; };
    vo.onMove = ^(NSUInteger n, id e) {
        (void)n;
        fakeNow += 0.1;
        (void)[e accessibilityAttributeValue:NSAccessibilityRoleAttribute];
        (void)[e accessibilityAttributeValue:NSAccessibilityTitleAttribute];
        fakeNow += 0.1;
        fake.cpu += 4;
    };
    return vo;
}

static NSArray *stepRefs(NSDictionary *walk) {
    NSMutableArray *refs = [NSMutableArray array];
    for (NSDictionary *s in walk[@"steps"]) [refs addObject:s[@"ref"]];
    return refs;
}

// The fixture's elements as VoiceOver's cursor finds them, with their frames as the AX API answers
// them (top left), asked while nothing is logged.
static FakeVoiceOver *voiceOverOver(Fixture f, InProcessAsker *asker) {
    id send = child(f, 0), g = child(f, 1), cancel = child(f, 2);
    NSArray *kids = [g accessibilityAttributeValue:NSAccessibilityChildrenAttribute];
    id a = kids[0], b = kids[1];
    FakeVoiceOver *vo = voiceOverWith(@[voLeaf(send), voNode(g, @[voLeaf(a), voLeaf(b)]), voLeaf(cancel)],
                                      @[send, g, a, b, cancel], asker);
    vo.lengthOf = ^NSInteger(id e) { return e == b ? 0 : 9; };
    return vo;
}

static NSString *jsonText(id object) {
    return [[[NSString alloc] initWithData:[NSJSONSerialization dataWithJSONObject:object options:0 error:NULL]
                                  encoding:NSUTF8StringEncoding] autorelease];
}

static NSString *walkSample = nil;   // the walk above, as the reader writes it

// The same JSON as text with keys in order and booleans spelled out, so two walks compare by what they say
// on the wire (NSNumber's isEqual: takes true for 1).
static void canonical(id v, NSMutableString *out) {
    if ([v isKindOfClass:[NSDictionary class]]) {
        [out appendString:@"{"];
        for (NSString *k in [[v allKeys] sortedArrayUsingSelector:@selector(compare:)]) {
            [out appendFormat:@"\"%@\":", k];
            canonical(v[k], out);
            [out appendString:@","];
        }
        [out appendString:@"}"];
    } else if ([v isKindOfClass:[NSArray class]]) {
        [out appendString:@"["];
        for (id e in v) { canonical(e, out); [out appendString:@","]; }
        [out appendString:@"]"];
    } else if (v == [NSNull null]) [out appendString:@"null"];
    else if ([v isKindOfClass:[NSNumber class]] && CFGetTypeID(v) == CFBooleanGetTypeID()) [out appendString:[v boolValue] ? @"true" : @"false"];
    else if ([v isKindOfClass:[NSNumber class]]) [out appendFormat:@"%@", v];
    else [out appendFormat:@"\"%@\"", v];
}

static NSString *canonicalOf(NSString *json) {
    NSMutableString *out = [NSMutableString string];
    canonical([NSJSONSerialization JSONObjectWithData:[json dataUsingEncoding:NSUTF8StringEncoding] options:0 error:NULL], out);
    return out;
}

// tests/fixtures/a11y-reader/reader-walk-sample.json is that walk, which tests/base/test_a11y_check.py runs through the
// report's validator: the two sides meet on this file. PORTHOLE_REGEN_GOLDEN=1 rewrites it.
static void test_the_walk_on_the_wire_is_the_committed_sample_the_report_validates(void) {
    assert(walkSample);
    NSString *path = [@PORTHOLE_A11Y_FIXTURES stringByAppendingPathComponent:@"../a11y-reader/reader-walk-sample.json"];
    if (getenv("PORTHOLE_REGEN_GOLDEN")) [walkSample writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    NSString *committed = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:NULL];
    assert(committed && [canonicalOf(committed) isEqual:canonicalOf(walkSample)]);
    printf("  ok test_the_walk_on_the_wire_is_the_committed_sample_the_report_validates\n");
}

static void test_the_walk_goes_depth_first_and_records_what_voiceover_asked_at_each_step(void) {
    Fixture f = walkable();
    InProcessAsker *asker = askerFor(f);
    FakeVoiceOver *vo = voiceOverOver(f, asker);
    vo.follows = @YES;
    FakeApplication *app = applicationOf(f);
    assert(PortholeReaderSetMode(app, asker, @"observe") == 1);   // as porthole check-a11y leaves it
    NSString *refusal = nil;
    int signalled = 0;
    NSDictionary *walk = PortholeReaderWalk(app, 4242, asker, vo, @"observe", 400, &refusal, &signalled);
    assert(walk && !refusal && !signalled);
    assert([[NSSet setWithArray:[walk allKeys]] isEqual:([NSSet setWithArray:@[@"steps", @"restored"]])]);
    assert([walk[@"restored"] isEqual:@YES]);
    // Right onto the button and the group, into the group (its button is as big as it is, and still a
    // step), right to the field, out at the end of that row, right to the last button; the top row done.
    NSArray *refs = @[R(@"send"), R(@"g"), R(@"a"), R(@"b"), R(@"cancel")];
    NSArray *steps = walk[@"steps"];
    assert(steps.count == refs.count);
    for (NSUInteger i = 0; i < refs.count; i++) {
        NSDictionary *s = steps[i];
        assert([[NSSet setWithArray:[s allKeys]] isEqual:([NSSet setWithArray:@[@"n", @"phrase_length", @"empty", @"new_phrase", @"slow",
                                                                                 @"ref", @"questions", @"cpu_ms"]])]);
        assert([s[@"n"] isEqual:@(i + 1)] && [s[@"ref"] isEqual:refs[i]]);
        assert([s[@"phrase_length"] isEqual:@(i == 3 ? 0 : 9)] && [s[@"empty"] isEqual:@(i == 3)]);
        assert([s[@"new_phrase"] isEqual:@YES] && [s[@"slow"] isEqual:@NO]);
        assert([s[@"cpu_ms"] isEqual:@4]);
        NSArray *qs = s[@"questions"];
        assert(qs.count == 2);   // its own move's questions only
        assert([qs[0][@"q"] isEqual:@"AXRole"] && [qs[1][@"q"] isEqual:@"AXTitle"]);
        for (NSDictionary *q in qs) {
            assert([q[@"ref"] isEqual:refs[i]]);
            assert([[NSSet setWithArray:[q allKeys]] isEqual:([NSSet setWithArray:@[@"t", @"ref", @"q", @"param", @"answer", @"length", @"empty"]])]);
            assert(PortholeAccessibilityKnows(@"log_words", q[@"answer"]));
        }
    }
    // The log started afresh once the walk knew where everything was: its own reading isn't in it.
    assert(vo.moves == 8);
    assert([PortholeReaderLog(app, asker)[@"log"] count] == 1 + 2 * 8);
    // Following focus off before VoiceOver starts, the app in front; then all put back, the
    // preference first.
    NSArray *expected = @[@"follows 0", @"vo on", @"probe", @"activate 4242", @"forget", @"look", @"move", @"look", @"move", @"look", @"into", @"look",
                          @"move", @"look", @"move", @"look", @"out", @"look", @"move", @"look", @"move", @"look",
                          @"follows 1", @"vo off", @"follows 1", @"activate 77", @"forget"];
    assert([vo.calls isEqual:expected]);
    assert(!vo.running && [vo.follows isEqual:@YES]);
    // Observing only moves VoiceOver's cursor: nothing performed, clicked, selected or typed; each
    // script guarded.
    for (NSString *script in vo.scripts) {
        if ([script isEqual:PortholeWalkProbeScript]) continue;   // its own short guard
        assert([script rangeOfString:@"with timeout of 20 seconds"].location != NSNotFound);
        for (NSString *never in @[@"perform", @"keystroke", @"key code", @"click", @"select", @"press"])
            assert([script rangeOfString:never].location == NSNotFound);
    }
    assert([PortholeWalkMoveScript rangeOfString:@"tell vo cursor to move right"].location != NSNotFound);
    assert([PortholeWalkIntoScript rangeOfString:@"tell vo cursor to move into item"].location != NSNotFound);
    assert([PortholeWalkOutScript rangeOfString:@"tell vo cursor to move out of item"].location != NSNotFound);
    NSString *json = jsonText(walk);
    for (NSString *content in @[@"Send", @"Cancel", @"Attach", @"Tools", @"hello", @"Sign In", @"Email"])
        assert([json rangeOfString:content].location == NSNotFound);
    // On the wire a flag is true or false, never 0 or 1 (the report's validator takes JSON booleans only).
    assert([json rangeOfString:@"\"empty\":true"].location != NSNotFound);
    assert([json rangeOfString:@"\"empty\":false"].location != NSNotFound);
    assert([json rangeOfString:@"\"restored\":true"].location != NSNotFound);
    assert([json rangeOfString:@"\"empty\":0"].location == NSNotFound && [json rangeOfString:@"\"empty\":1"].location == NSNotFound);
    for (NSDictionary *s in walk[@"steps"])
        for (NSDictionary *q in s[@"questions"]) assert(CFGetTypeID(q[@"empty"]) == CFBooleanGetTypeID());
    for (NSDictionary *s in walk[@"steps"])
        for (NSString *flag in @[@"empty", @"new_phrase", @"slow"]) assert(CFGetTypeID(s[flag]) == CFBooleanGetTypeID());
    // Each look within the usual 20 seconds: none was slow.
    for (NSNumber *t in vo.lookTimeouts) assert([t isEqual:@20]);
    walkSample = [json copy];
    printf("  ok test_the_walk_goes_depth_first_and_records_what_voiceover_asked_at_each_step\n");
}

static void test_a_locked_screen_or_voiceover_closed_to_applescript_is_refused_first(void) {
    Fixture f = walkable();
    InProcessAsker *asker = askerFor(f);
    FakeVoiceOver *vo = voiceOverOver(f, asker);
    assert(PortholeWalkRefusal(vo) == nil);
    vo.locked = YES;
    assert([PortholeWalkRefusal(vo) rangeOfString:@"locked"].location != NSNotFound);
    NSString *refusal = nil;
    int signalled = 0;
    assert(PortholeReaderWalk(applicationOf(f), 4242, asker, vo, @"observe", 400, &refusal, &signalled) == nil);
    assert([refusal rangeOfString:@"locked"].location != NSNotFound);
    vo.locked = NO;
    vo.allowed = NO;
    refusal = nil;
    assert(PortholeReaderWalk(applicationOf(f), 4242, asker, vo, @"observe", 400, &refusal, &signalled) == nil);
    assert([refusal rangeOfString:@"VoiceOver Utility › General › Allow VoiceOver to be controlled with AppleScript"].location != NSNotFound);
    assert([PortholeWalkRefusal(vo) isEqual:refusal]);
    assert(vo.calls.count == 0 && vo.scripts.count == 0);
    assert([[f.view accessibilityAttributeValue:@"PortholeCheckMode"] isEqual:@"off"]);
    // No Porthole window: nil, and no refusal.
    vo.allowed = YES;
    refusal = nil;
    assert(PortholeReaderWalk([[[FakeApplication alloc] init] autorelease], 4242, asker, vo, @"observe", 400, &refusal, &signalled) == nil);
    assert(!refusal && vo.calls.count == 0);
    printf("  ok test_a_locked_screen_or_voiceover_closed_to_applescript_is_refused_first\n");
}

static void test_a_step_that_throws_still_puts_voiceover_back(void) {
    Fixture f = walkable();
    InProcessAsker *asker = askerFor(f);
    FakeVoiceOver *vo = voiceOverOver(f, asker);
    vo.running = YES;   // the user's own VoiceOver, its preference unset
    void (^moved)(NSUInteger, id) = [[vo.onMove copy] autorelease];
    vo.onMove = ^(NSUInteger n, id e) {
        if (n == 2) [NSException raise:@"VoiceOverWentAway" format:@"gone"];
        moved(n, e);
    };
    struct sigaction before, after;
    sigaction(SIGINT, NULL, &before);
    BOOL thrown = NO;
    @try {
        NSString *refusal = nil;
        int signalled = 0;
        PortholeReaderWalk(applicationOf(f), 4242, asker, vo, @"observe", 400, &refusal, &signalled);
    } @catch (NSException *e) {
        thrown = [e.name isEqual:@"VoiceOverWentAway"];
    }
    assert(thrown);
    NSArray *expected = @[@"vo off", @"follows 0", @"vo on", @"probe", @"activate 4242", @"forget", @"look", @"move", @"look", @"move",
                          @"follows unset", @"vo off", @"follows unset", @"vo on", @"activate 77", @"forget"];
    assert([vo.calls isEqual:expected]);
    assert(vo.running && vo.follows == nil);
    sigaction(SIGINT, NULL, &after);
    assert(after.sa_handler == before.sa_handler);
    printf("  ok test_a_step_that_throws_still_puts_voiceover_back\n");
}

static void test_sigint_stops_the_walk_within_its_move_and_puts_voiceover_back(void) {
    Fixture f = walkable();
    InProcessAsker *asker = askerFor(f);
    FakeVoiceOver *vo = voiceOverOver(f, asker);
    void (^moved)(NSUInteger, id) = [[vo.onMove copy] autorelease];
    vo.onMove = ^(NSUInteger n, id e) {
        moved(n, e);
        if (n == 2) raise(SIGINT);
    };
    signal(SIGINT, SIG_IGN);   // whatever it was before, it is again after
    NSString *refusal = nil;
    int signalled = 0;
    NSDictionary *walk = PortholeReaderWalk(applicationOf(f), 4242, asker, vo, @"observe", 400, &refusal, &signalled);
    assert(signalled == SIGINT);
    assert([walk[@"steps"] count] == 1 && [walk[@"restored"] isEqual:@YES]);   // no look after the move
    assert([[vo.calls subarrayWithRange:NSMakeRange(vo.calls.count - 6, 6)]
               isEqual:(@[@"move", @"follows unset", @"vo off", @"follows unset", @"activate 77", @"forget"])]);
    assert(!vo.running && vo.moves == 2);
    struct sigaction now;
    sigaction(SIGINT, NULL, &now);
    assert(now.sa_handler == SIG_IGN);
    signal(SIGINT, SIG_DFL);
    printf("  ok test_sigint_stops_the_walk_within_its_move_and_puts_voiceover_back\n");
}

// However slow VoiceOver is, a walk told to stop has put it back within PortholeWalkStopWithin, the
// time porthole check-a11y gives it: the move under way, the user's VoiceOver quit and started again.
static void test_a_slow_voiceover_is_put_back_within_the_time_allowed(void) {
    Fixture f = walkable();
    InProcessAsker *asker = askerFor(f);
    FakeVoiceOver *vo = voiceOverOver(f, asker);
    vo.running = YES;
    vo.slow = YES;
    __block NSTimeInterval told = 0;
    void (^moved)(NSUInteger, id) = [[vo.onMove copy] autorelease];
    vo.onMove = ^(NSUInteger n, id e) {
        moved(n, e);
        if (n == 2) { told = fakeNow; raise(SIGINT); }
    };
    signal(SIGINT, SIG_DFL);
    NSString *refusal = nil;
    int signalled = 0;
    NSDictionary *walk = PortholeReaderWalk(applicationOf(f), 4242, asker, vo, @"observe", 400, &refusal, &signalled);
    assert(signalled == SIGINT && [walk[@"restored"] isEqual:@YES] && vo.running);
    assert(told > 0 && fakeNow - told <= PortholeWalkStopWithin);

    // The worst it may take once told, summed, fits the time allowed, which bin/porthole's grace
    // (_cgrace, in 0.2 s ticks, kept beside it: tests/test_check_a11y.bats compares the two) gives it:
    // the AppleScript under way (a slow look's pause and second asking, with its settle and the
    // marker's wait), a menu closed, VoiceOver quit (twice its step, then 2 s more) and the user's own
    // started again (twice its step).
    NSTimeInterval worst = PortholeWalkSlowPause + PortholeWalkSlowAnswerWithin + PortholeWalkSettleKeystroke / 1000.0 +
                           PortholeWalkMarkerWait + PortholeWalkCloseMenuWithin + (2 * PortholeWalkRestoreStep + 2) +
                           2 * PortholeWalkRestoreStep;
    assert(worst <= PortholeWalkStopWithin);
    assert(PortholeWalkCloseMenuWithin <= 2);
    assert([PortholeWalkCloseMenuNowScript rangeOfString:@"with timeout of 2 seconds"].location != NSNotFound &&
           [PortholeWalkCloseMenuNowScript rangeOfString:@"key code 53"].location != NSNotFound);
    printf("  ok test_a_slow_voiceover_is_put_back_within_the_time_allowed\n");
}

static void test_the_walk_stops_at_its_step_limit_or_when_voiceover_stops_answering(void) {
    Fixture f = walkable();
    InProcessAsker *asker = askerFor(f);
    FakeVoiceOver *vo = voiceOverOver(f, asker);
    NSString *refusal = nil;
    int signalled = 0;
    NSDictionary *walk = PortholeReaderWalk(applicationOf(f), 4242, asker, vo, @"observe", 3, &refusal, &signalled);
    assert([walk[@"steps"] count] == 3 && vo.moves == 3);
    vo = voiceOverOver(f, asker);
    vo.mute = YES;   // no answer
    walk = PortholeReaderWalk(applicationOf(f), 4242, asker, vo, @"observe", 400, &refusal, &signalled);
    assert([walk[@"steps"] count] == 0 && vo.moves == 0 && [walk[@"restored"] isEqual:@YES] && !vo.running);   // not even its first look
    printf("  ok test_the_walk_stops_at_its_step_limit_or_when_voiceover_stops_answering\n");
}

// VoiceOver's cursor on something with no bounds (live, on Signal's open conversation) answers them as
// missing value: VoiceOver is still answering, and the walk goes on, the step placed nowhere.
static void test_a_cursor_with_no_bounds_does_not_end_the_walk(void) {
    Fixture f = walkable();
    InProcessAsker *asker = askerFor(f);
    FakeVoiceOver *vo = voiceOverOver(f, asker);
    vo.unbounded = YES;
    NSString *refusal = nil;
    int signalled = 0;
    NSDictionary *walk = PortholeReaderWalk(applicationOf(f), 4242, asker, vo, @"observe", 3, &refusal, &signalled);
    assert([walk[@"steps"] count] == 3 && vo.moves == 3 && !walk[@"ended"]);
    printf("  ok test_a_cursor_with_no_bounds_does_not_end_the_walk\n");
}

// A freshly launched VoiceOver times out every AppleEvent until it has settled, even ones sent later
// (seen live on 10.9): the walk sends it none until PortholeWalkVoiceOverSettle has passed since
// it started, then probes it with a short timeout, again and again, until it answers.
static void test_voiceover_is_left_to_settle_before_it_is_probed(void) {
    Fixture f = walkable();
    InProcessAsker *asker = askerFor(f);
    FakeVoiceOver *vo = voiceOverOver(f, asker);
    vo.answersAfter = PortholeWalkVoiceOverSettle + 3;   // settles later than usual: probed more than once
    NSString *refusal = nil;
    int signalled = 0;
    NSDictionary *walk = PortholeReaderWalk(applicationOf(f), 4242, asker, vo, @"observe", 400, &refusal, &signalled);
    assert(PortholeWalkVoiceOverSettle >= 5);
    assert(vo.firstProbeAt >= vo.startedAt + PortholeWalkVoiceOverSettle);
    NSUInteger on = [vo.calls indexOfObject:@"vo on"], probe = [vo.calls indexOfObject:@"probe"];
    assert(on != NSNotFound && probe == on + 1);   // nothing else asked of it in between
    NSUInteger probes = 0;
    for (NSString *c in vo.calls) probes += [c isEqual:@"probe"];
    assert(probes > 1);
    assert([PortholeWalkProbeScript rangeOfString:@"with timeout of 2 seconds"].location != NSNotFound);
    assert([PortholeWalkProbeScript rangeOfString:@"get bounds of vo cursor"].location != NSNotFound);
    assert(walk[@"ended"] == nil && [walk[@"steps"] count] == 5 && [walk[@"restored"] isEqual:@YES]);
    printf("  ok test_voiceover_is_left_to_settle_before_it_is_probed\n");
}

// One that never answers: the walk gives up within its budget, puts everything back, and says why.
static void test_a_voiceover_that_never_answers_ends_the_walk_saying_so(void) {
    Fixture f = walkable();
    InProcessAsker *asker = askerFor(f);
    FakeVoiceOver *vo = voiceOverOver(f, asker);
    vo.follows = @YES;
    vo.answersAfter = 100000;
    NSString *refusal = nil;
    int signalled = 0;
    NSTimeInterval from = fakeNow;
    NSDictionary *walk = PortholeReaderWalk(applicationOf(f), 4242, asker, vo, @"observe", 400, &refusal, &signalled);
    assert(walk && !refusal && !signalled);
    assert([walk[@"ended"] isEqual:@"voiceover-didnt-start"]);
    assert(PortholeAccessibilityKnows(@"walk_endings", walk[@"ended"]));
    assert([walk[@"steps"] count] == 0 && [walk[@"restored"] isEqual:@YES] && !vo.running && [vo.follows isEqual:@YES]);
    assert(![vo.calls containsObject:@"move"] && ![vo.calls containsObject:@"activate 4242"]);
    assert(fakeNow - from <= PortholeWalkVoiceOverStart + 5);
    // One that stops answering mid-walk says that instead.
    vo = voiceOverOver(f, asker);
    vo.mute = YES;
    walk = PortholeReaderWalk(applicationOf(f), 4242, asker, vo, @"observe", 400, &refusal, &signalled);
    assert([walk[@"ended"] isEqual:@"voiceover-stopped-answering"]);
    assert(PortholeAccessibilityKnows(@"walk_endings", walk[@"ended"]));
    printf("  ok test_a_voiceover_that_never_answers_ends_the_walk_saying_so\n");
}


static void test_the_walk_handles_trailing_containers(void) {
    // Top-level trailing container whose last child has different bounds: send, g{a, b}.
    NSMutableDictionary *send = node(@"send", @"AXButton", @"Send", @[]);
    NSMutableDictionary *g = node(@"g", @"AXGroup", @"Tools", @[@"a", @"b"]);
    NSMutableDictionary *a = node(@"a", @"AXButton", @"Attach", @[]);
    NSMutableDictionary *b = text(@"b", @"hello");
    send[@"extents"] = @[@10, @20, @100, @30];
    g[@"extents"] = @[@10, @60, @300, @80];
    a[@"extents"] = @[@10, @60, @100, @30];
    b[@"extents"] = @[@20, @100, @100, @30];
    buildApp(@[@"send", @"g"], @[send, g, a, b]);
    Fixture f = served();
    InProcessAsker *asker = askerFor(f);
    id eSend = child(f, 0), eG = child(f, 1);
    NSArray *gKids = [eG accessibilityAttributeValue:NSAccessibilityChildrenAttribute];
    id eA = gKids[0], eB = gKids[1];
    FakeVoiceOver *vo = voiceOverWith(@[voLeaf(eSend), voNode(eG, @[voLeaf(eA), voLeaf(eB)])],
                                      @[eSend, eG, eA, eB], asker);
    NSString *refusal = nil;
    int signalled = 0;
    NSDictionary *walk = PortholeReaderWalk(applicationOf(f), 4242, asker, vo, @"observe", 20, &refusal, &signalled);
    assert(walk && !refusal && !signalled && [walk[@"restored"] isEqual:@YES]);
    assert([stepRefs(walk) isEqual:(@[R(@"send"), R(@"g"), R(@"a"), R(@"b")])]);
    assert(vo.moves == 7);
    assert([vo.calls isEqual:(@[@"follows 0", @"vo on", @"probe", @"activate 4242", @"forget", @"look", @"move", @"look", @"move", @"look",
                                @"into", @"look", @"move", @"look", @"move", @"look", @"out", @"look", @"move", @"look",
                                @"follows unset", @"vo off", @"follows unset", @"activate 77", @"forget"])]);

    // Nested trailing container whose last child has different bounds, followed by a sibling:
    // send, outer{a, inner{c}}, cancel.
    NSMutableDictionary *outer = node(@"outer", @"AXGroup", @"Tools", @[@"a", @"inner"]);
    NSMutableDictionary *inner = node(@"inner", @"AXGroup", @"More", @[@"c"]);
    NSMutableDictionary *c = node(@"c", @"AXButton", @"Attach", @[]);
    NSMutableDictionary *cancel = node(@"cancel", @"AXButton", @"Cancel", @[]);
    outer[@"extents"] = @[@10, @60, @300, @140];
    a[@"extents"] = @[@20, @70, @80, @30];
    inner[@"extents"] = @[@20, @110, @260, @70];
    c[@"extents"] = @[@30, @120, @80, @30];
    cancel[@"extents"] = @[@10, @220, @100, @30];
    buildApp(@[@"send", @"outer", @"cancel"], @[send, outer, a, inner, c, cancel]);
    f = served();
    asker = askerFor(f);
    eSend = child(f, 0);
    id eOuter = child(f, 1), eCancel = child(f, 2);
    NSArray *outerKids = [eOuter accessibilityAttributeValue:NSAccessibilityChildrenAttribute];
    eA = outerKids[0];
    id eInner = outerKids[1];
    id eC = [eInner accessibilityAttributeValue:NSAccessibilityChildrenAttribute][0];
    vo = voiceOverWith(@[voLeaf(eSend), voNode(eOuter, @[voLeaf(eA), voNode(eInner, @[voLeaf(eC)])]), voLeaf(eCancel)],
                       @[eSend, eOuter, eA, eInner, eC, eCancel], asker);
    walk = PortholeReaderWalk(applicationOf(f), 4242, asker, vo, @"observe", 20, &refusal, &signalled);
    assert(walk && !refusal && !signalled && [walk[@"restored"] isEqual:@YES]);
    assert([stepRefs(walk) isEqual:(@[R(@"send"), R(@"outer"), R(@"a"), R(@"inner"), R(@"c"), R(@"cancel")])]);
    assert(vo.moves == 11);

    // Nested trailing container inside a top-level trailing container: send, outer{a, inner{c}}.
    buildApp(@[@"send", @"outer"], @[send, outer, a, inner, c]);
    f = served();
    asker = askerFor(f);
    eSend = child(f, 0);
    eOuter = child(f, 1);
    outerKids = [eOuter accessibilityAttributeValue:NSAccessibilityChildrenAttribute];
    eA = outerKids[0];
    eInner = outerKids[1];
    eC = [eInner accessibilityAttributeValue:NSAccessibilityChildrenAttribute][0];
    vo = voiceOverWith(@[voLeaf(eSend), voNode(eOuter, @[voLeaf(eA), voNode(eInner, @[voLeaf(eC)])])],
                       @[eSend, eOuter, eA, eInner, eC], asker);
    walk = PortholeReaderWalk(applicationOf(f), 4242, asker, vo, @"observe", 20, &refusal, &signalled);
    assert(walk && !refusal && !signalled && [walk[@"restored"] isEqual:@YES]);
    assert([stepRefs(walk) isEqual:(@[R(@"send"), R(@"outer"), R(@"a"), R(@"inner"), R(@"c")])]);
    assert(vo.moves == 10);
    printf("  ok test_the_walk_handles_trailing_containers\n");
}

static void test_the_walk_skips_entering_a_container_when_voiceover_refuses(void) {
    // Refusal where no child covers the container's center (`place == nil`): send, g{a}, cancel.
    NSMutableDictionary *send = node(@"send", @"AXButton", @"Send", @[]);
    NSMutableDictionary *g = node(@"g", @"AXGroup", @"Tools", @[@"a"]);
    NSMutableDictionary *a = node(@"a", @"AXButton", @"Attach", @[]);
    NSMutableDictionary *cancel = node(@"cancel", @"AXButton", @"Cancel", @[]);
    send[@"extents"] = @[@10, @20, @100, @30];
    g[@"extents"] = @[@10, @60, @300, @80];
    a[@"extents"] = @[@10, @60, @100, @30];
    cancel[@"extents"] = @[@10, @160, @100, @30];
    buildApp(@[@"send", @"g", @"cancel"], @[send, g, a, cancel]);
    Fixture f = served();
    InProcessAsker *asker = askerFor(f);
    id eSend = child(f, 0), eG = child(f, 1), eCancel = child(f, 2);
    id eA = [eG accessibilityAttributeValue:NSAccessibilityChildrenAttribute][0];
    FakeVoiceOver *vo = voiceOverWith(@[voLeaf(eSend), voLeaf(eG), voLeaf(eCancel)], @[eSend, eG, eA, eCancel], asker);
    NSString *refusal = nil;
    int signalled = 0;
    NSDictionary *walk = PortholeReaderWalk(applicationOf(f), 4242, asker, vo, @"observe", 20, &refusal, &signalled);
    assert(walk && !refusal && !signalled && [walk[@"restored"] isEqual:@YES]);
    assert([stepRefs(walk) isEqual:(@[R(@"send"), R(@"g"), R(@"cancel")])]);
    assert(vo.moves == 5);
    assert([vo.calls isEqual:(@[@"follows 0", @"vo on", @"probe", @"activate 4242", @"forget", @"look", @"move", @"look", @"move", @"look",
                                @"into", @"look", @"move", @"look", @"move", @"look",
                                @"follows unset", @"vo off", @"follows unset", @"activate 77", @"forget"])]);

    // Refusal where a descendant covers the container's center (with different bounds), inside an
    // outer container: send, outer{g{a}, b}, cancel. `inside` keeps `outer`, moves on to `b`, then `cancel`.
    NSMutableDictionary *outer = node(@"outer", @"AXGroup", @"Tools", @[@"g", @"b"]);
    NSMutableDictionary *b = node(@"b", @"AXButton", @"Attach", @[]);
    outer[@"extents"] = @[@10, @60, @300, @160];
    g[@"extents"] = @[@20, @70, @280, @80];
    a[@"extents"] = @[@110, @80, @100, @60];   // covers g's center (160, 110)
    b[@"extents"] = @[@20, @170, @100, @30];
    cancel[@"extents"] = @[@10, @240, @100, @30];
    buildApp(@[@"send", @"outer", @"cancel"], @[send, outer, g, a, b, cancel]);
    f = served();
    asker = askerFor(f);
    eSend = child(f, 0);
    id eOuter = child(f, 1);
    eCancel = child(f, 2);
    NSArray *outerKids = [eOuter accessibilityAttributeValue:NSAccessibilityChildrenAttribute];
    eG = outerKids[0];
    id eB = outerKids[1];
    eA = [eG accessibilityAttributeValue:NSAccessibilityChildrenAttribute][0];
    vo = voiceOverWith(@[voLeaf(eSend), voNode(eOuter, @[voLeaf(eG), voLeaf(eB)]), voLeaf(eCancel)],
                       @[eSend, eOuter, eG, eA, eB, eCancel], asker);
    walk = PortholeReaderWalk(applicationOf(f), 4242, asker, vo, @"observe", 20, &refusal, &signalled);
    assert(walk && !refusal && !signalled && [walk[@"restored"] isEqual:@YES]);
    assert([stepRefs(walk) isEqual:(@[R(@"send"), R(@"outer"), R(@"g"), R(@"b"), R(@"cancel")])]);
    assert(vo.moves == 9);

    // Refusal on a top-level trailing container: send, g{a}.
    g[@"extents"] = @[@10, @60, @300, @80];
    a[@"extents"] = @[@110, @70, @100, @60];
    buildApp(@[@"send", @"g"], @[send, g, a]);
    f = served();
    asker = askerFor(f);
    eSend = child(f, 0);
    eG = child(f, 1);
    eA = [eG accessibilityAttributeValue:NSAccessibilityChildrenAttribute][0];
    vo = voiceOverWith(@[voLeaf(eSend), voLeaf(eG)], @[eSend, eG, eA], asker);
    walk = PortholeReaderWalk(applicationOf(f), 4242, asker, vo, @"observe", 20, &refusal, &signalled);
    assert(walk && !refusal && !signalled && [walk[@"restored"] isEqual:@YES]);
    assert([stepRefs(walk) isEqual:(@[R(@"send"), R(@"g")])]);
    assert(vo.moves == 4);
    printf("  ok test_the_walk_skips_entering_a_container_when_voiceover_refuses\n");
}

static void test_the_cursor_is_placed_by_its_bounds(void) {
    NSDictionary *w = @{@"ref": @":1.2/w", @"frame": @[@0, @0, @800, @600], @"path": @"0:", @"role": @"AXGroup", @"kids": @2};
    NSDictionary *a = @{@"ref": @":1.2/a", @"frame": @[@10, @20, @100, @30], @"path": @"0:0", @"role": @"AXGroup", @"kids": @1};
    NSDictionary *b = @{@"ref": @":1.2/b", @"frame": @[@10, @20, @100, @30], @"path": @"0:0/0", @"role": @"AXButton", @"kids": @0};
    NSDictionary *c = @{@"ref": @":1.2/c", @"frame": @[@300, @300, @50, @50], @"path": @"0:1", @"role": @"AXButton", @"kids": @0};
    NSArray *placed = @[w, a, b, c];
    assert(PortholeWalkPlaceAt(placed, NSMakeRect(10.4, 19.6, 100, 30), nil) == a);   // the shallowest that is it
    assert(PortholeWalkPlaceAt(placed, NSMakeRect(10, 20, 100, 30), a) == b);         // inside the one interacted with
    assert(PortholeWalkPlaceAt(placed, NSMakeRect(305, 305, 10, 10), nil) == c);      // the smallest around it
    assert(PortholeWalkPlaceAt(placed, NSMakeRect(305, 305, 10, 10), a) == nil);      // not inside it
    assert(PortholeWalkPlaceAt(placed, NSMakeRect(900, 900, 10, 10), nil) == nil);
    printf("  ok test_the_cursor_is_placed_by_its_bounds\n");
}

// The act walk's app: Send, Close (a close button), a group holding Attach and a text field, Cancel;
// and a menu bar of Apple, File and Edit. The first keystroke is silent, others speak.
typedef struct {
    Fixture f;
    InProcessAsker *asker;
    FakeVoiceOver *vo;
    FakeApplication *application;
    FakeMenuBarElement *appleMenu, *fileMenu, *editMenu;
} ActFixture;

static ActFixture actFixtureWithField(NSString *fieldRole) {
    ActFixture x;
    NSMutableDictionary *send = node(@"send", @"AXButton", @"Send", @[]);
    send[@"actions"] = @[@"click"];
    send[@"extents"] = @[@10, @20, @100, @30];
    NSMutableDictionary *closeBtn = node(@"close", @"AXButton", @"Close", @[]);
    closeBtn[@"subrole"] = @"AXCloseButton";
    closeBtn[@"actions"] = @[@"click"];
    closeBtn[@"extents"] = @[@120, @20, @30, @30];
    NSMutableDictionary *g = node(@"g", @"AXGroup", @"Tools", @[@"a", @"b"]);
    g[@"extents"] = @[@10, @60, @300, @80];
    NSMutableDictionary *a = node(@"a", @"AXButton", @"Attach", @[]);
    a[@"actions"] = @[@"click"];
    a[@"extents"] = @[@10, @60, @100, @30];
    NSMutableDictionary *b = text(@"b", @"hello");
    b[@"role"] = fieldRole;
    b[@"extents"] = @[@20, @100, @100, @30];
    NSMutableDictionary *cancel = node(@"cancel", @"AXButton", @"Cancel", @[]);
    cancel[@"actions"] = @[@"click"];
    cancel[@"extents"] = @[@10, @160, @100, @30];
    buildApp(@[@"send", @"close", @"g", @"cancel"], @[send, closeBtn, g, a, b, cancel]);
    x.f = served();
    x.asker = askerFor(x.f);

    id eSend = child(x.f, 0), eClose = child(x.f, 1), eG = child(x.f, 2), eCancel = child(x.f, 3);
    NSArray *gKids = [eG accessibilityAttributeValue:NSAccessibilityChildrenAttribute];
    id eA = gKids[0], eB = gKids[1];
    x.vo = voiceOverWith(@[voLeaf(eSend), voLeaf(eClose), voNode(eG, @[voLeaf(eA), voLeaf(eB)]), voLeaf(eCancel)],
                         @[eSend, eClose, eG, eA, eB, eCancel], x.asker);
    __block NSUInteger keyIdx = 0;
    x.vo.lengthForAct = ^NSInteger(NSString *call, NSUInteger index) {
        (void)index;
        if ([call isEqual:@"keystroke"] || [call isEqual:@"keycode"]) {
            keyIdx++;
            return keyIdx == 1 ? 0 : 4;
        }
        return 7;
    };

    x.appleMenu = [[[FakeMenuBarElement alloc] init] autorelease];
    x.appleMenu.role = @"AXMenuBarItem"; x.appleMenu.title = @"Apple"; x.appleMenu.actions = @[NSAccessibilityPressAction];
    x.fileMenu = [[[FakeMenuBarElement alloc] init] autorelease];
    x.fileMenu.role = @"AXMenuBarItem"; x.fileMenu.title = @"File"; x.fileMenu.actions = @[NSAccessibilityPressAction];
    x.editMenu = [[[FakeMenuBarElement alloc] init] autorelease];
    x.editMenu.role = @"AXMenuBarItem"; x.editMenu.title = @"Edit"; x.editMenu.actions = @[NSAccessibilityPressAction];
    FakeMenuBarElement *menuBar = [[[FakeMenuBarElement alloc] init] autorelease];
    menuBar.role = @"AXMenuBar";
    menuBar.children = @[x.appleMenu, x.fileMenu, x.editMenu];
    x.application = applicationOf(x.f);
    x.application.menuBar = menuBar;
    return x;
}

static ActFixture actFixture(void) { return actFixtureWithField(@"AXTextField"); }

// The calls VoiceOver was asked for after the first `call`.
static NSArray *callsAfter(FakeVoiceOver *vo, NSString *call) {
    NSUInteger i = [vo.calls indexOfObject:call];
    return i == NSNotFound ? @[] : [vo.calls subarrayWithRange:NSMakeRange(i + 1, vo.calls.count - i - 1)];
}

// VoiceOver's last phrase stays what it last said when it says nothing, so each look, once it has read
// it, has VoiceOver output an invisible marker (U+200B) in its place: a step that leaves the marker
// said nothing new (phrase length 0, empty), and one that said exactly the same as the step before
// (an arrow over the character just typed) said something. Forgotten when the walk starts and ends.
static void test_a_step_where_voiceover_said_nothing_new_is_told_apart(void) {
    Fixture f = walkable();
    InProcessAsker *asker = askerFor(f);
    FakeVoiceOver *vo = voiceOverOver(f, asker);
    id send = child(f, 0), g = child(f, 1);
    id a = [g accessibilityAttributeValue:NSAccessibilityChildrenAttribute][0];
    // On the button it says nothing; on the group's button, the same as on the group.
    vo.phraseOf = ^id(NSString *lastCall, id element, NSUInteger actIndex) {
        (void)lastCall; (void)actIndex;
        if (element == send) return nil;
        if (element == a) return [NSValue valueWithPointer:g];
        return [NSValue valueWithPointer:element];
    };
    NSString *refusal = nil;
    int signalled = 0;
    NSDictionary *walk = PortholeReaderWalk(applicationOf(f), 4242, asker, vo, @"observe", 400, &refusal, &signalled);
    assert(walk && !walk[@"ended"]);
    NSArray *steps = walk[@"steps"];
    assert(steps.count == 5);
    BOOL fresh[] = {NO, YES, YES, YES, YES};
    for (NSUInteger i = 0; i < steps.count; i++) {
        assert([steps[i][@"new_phrase"] isEqual:@(fresh[i])]);
        if (!fresh[i]) assert([steps[i][@"phrase_length"] isEqual:@0] && [steps[i][@"empty"] isEqual:@YES]);
    }
    assert([steps[2][@"phrase_length"] isEqual:@9] && [steps[2][@"empty"] isEqual:@NO]);   // the same again
    NSUInteger forget = [vo.calls indexOfObject:@"forget"];
    assert(forget != NSNotFound && [vo.calls[forget + 1] isEqual:@"look"] && [vo.calls[forget + 2] isEqual:@"move"]);
    assert([[vo.calls lastObject] isEqual:@"forget"]);
    // The phrase never leaves the look's AppleScript: it reads it, outputs the marker after it, and
    // answers only a length, whether it was other than the marker, and the cursor's bounds.
    for (NSString *part in @[@"on look(secs, settle)", @"with timeout of (my remaining(started, secs)) seconds", @"content of last phrase",
                             @"output (character id 8203)", @"set changed to not (p is \"\" or (length of p is 1 and id of p is 8203))",
                             @"return {length of p, changed, b, took}"])
        assert([PortholeWalkLookScript rangeOfString:part].location != NSNotFound);
    assert([PortholeWalkLookScript rangeOfString:@"return p\n"].location == NSNotFound);
    assert([PortholeWalkLookScript rangeOfString:@"prev"].location == NSNotFound);
    // The marker is output only once the phrase is read and the bounds asked.
    assert([PortholeWalkLookScript rangeOfString:@"output (character id 8203)"].location >
           [PortholeWalkLookScript rangeOfString:@"set b to bounds of vo cursor"].location);
    // VoiceOver takes the marker a moment later: the look waits until it has, so that it can't land
    // after the next step's phrase and hide it.
    NSUInteger output = [PortholeWalkLookScript rangeOfString:@"output (character id 8203)"].location;
    NSRange wait = [PortholeWalkLookScript rangeOfString:@"if q is not missing value and length of q is 1 and id of q is 8203 then"];
    assert(wait.location != NSNotFound && wait.location > output &&
           wait.location < [PortholeWalkLookScript rangeOfString:@"  end tell\n"].location);
    // A look that times out is not swallowed as an empty phrase: its error goes on up.
    assert([PortholeWalkLookScript rangeOfString:@"if n is -1712 then error number n"].location != NSNotFound);

    // What VoiceOver says between steps (coming out of the group) is caught up with, not taken for
    // the next step's: the last button, saying nothing new after it, is no new phrase.
    vo = voiceOverOver(f, asker);
    id cancel = child(f, 2);
    vo.phraseOf = ^id(NSString *lastCall, id element, NSUInteger actIndex) {
        (void)actIndex;
        if ([lastCall isEqual:@"out"]) return @"group";
        if (element == cancel) return nil;
        return [NSValue valueWithPointer:element];
    };
    walk = PortholeReaderWalk(applicationOf(f), 4242, asker, vo, @"observe", 400, &refusal, &signalled);
    assert([stepRefs(walk) isEqual:(@[R(@"send"), R(@"g"), R(@"a"), R(@"b"), R(@"cancel")])]);
    assert([walk[@"steps"][4][@"new_phrase"] isEqual:@NO]);
    printf("  ok test_a_step_where_voiceover_said_nothing_new_is_told_apart\n");
}

static void test_a_walk_told_to_stop_with_a_menu_open_is_put_back_in_time(void) {
    // Told to stop with a menu open: it is closed within a short timeout of its own, and the rest is
    // put back in time all the same.
    ActFixture x = actFixture();
    x.vo.running = YES;
    __block NSTimeInterval menuTold = 0;
    FakeMenuBarElement *fileMenu = x.fileMenu;
    __block FakeVoiceOver *vo = x.vo;   // unretained: it owns the block
    x.vo.lengthForAct = ^NSInteger(NSString *call, NSUInteger index) {
        (void)index;
        if (fileMenu.pressed && !menuTold && [call isEqual:@"tab"]) {   // the File menu's look: slow from here on
            menuTold = fakeNow;
            vo.slow = YES;
            raise(SIGINT);
        }
        return 7;
    };
    NSString *refusal = nil;
    int signalled = 0;
    NSDictionary *walk = PortholeReaderWalk(x.application, 4242, x.asker, x.vo, @"act", 400, &refusal, &signalled);
    assert(signalled == SIGINT && menuTold > 0 && [walk[@"restored"] isEqual:@YES] && x.vo.running);
    assert(fakeNow - menuTold <= PortholeWalkStopWithin);
    assert([x.vo.scripts containsObject:PortholeWalkCloseMenuNowScript]);
    signal(SIGINT, SIG_DFL);
    printf("  ok test_a_walk_told_to_stop_with_a_menu_open_is_put_back_in_time\n");
}

// The look script itself, run in this process with VoiceOver's few words stood in for by the script's
// own (its last phrase a property, the marker taking at once unless told not to): nothing is asked of
// VoiceOver or the screen.
static NSString *lookStandIn(NSString *timeline) {
    NSString *body = PortholeWalkLookScript;
    body = [body stringByReplacingOccurrencesOfString:@"tell application \"VoiceOver\"" withString:@"tell me"];
    body = [body stringByReplacingOccurrencesOfString:@"content of last phrase" withString:@"my lastPhrase()"];
    body = [body stringByReplacingOccurrencesOfString:@"bounds of vo cursor" withString:@"{1, 2, 3, 4}"];
    body = [body stringByReplacingOccurrencesOfString:@"output (character id 8203)" withString:@"my output()"];
    assert([body rangeOfString:@"VoiceOver"].location == NSNotFound);
    return [NSString stringWithFormat:@"%@\n%@", timeline, body];
}

// Speech that comes late (VoiceOver busy with a step) is waited for, up to the look's settle, and
// told as that step's; a step that says nothing costs the settle and is told as nothing; a marker
// VoiceOver never takes is said so.
static void test_a_look_waits_for_late_speech_and_says_whether_its_marker_was_taken(void) {
    id<PortholeVoiceOverDriving> real = PortholeWalkerSystem();
    // The phrase arrives about 0.5 s on (the 10th time it is read, 0.05 s apart).
    NSString *late = lookStandIn(@"property reads : 0\nproperty lp : (character id 8203)\n"
                                 "on lastPhrase()\n  set my reads to (my reads) + 1\n"
                                 "  if (my reads) is 10 then set my lp to \"late phrase\"\n  return my lp\nend lastPhrase\n"
                                 "on output()\n  set my lp to (character id 8203)\nend output\n");
    NSInteger error = 0;
    NSAppleEventDescriptor *d = [real call:@"look" of:late with:@[@20, @(PortholeWalkSettleSpeech)] error:&error];
    assert(d && error == 0 && [d numberOfItems] == 4);
    assert([[[d descriptorAtIndex:1] stringValue] integerValue] == 11 && [[d descriptorAtIndex:2] booleanValue]);
    assert([[d descriptorAtIndex:4] booleanValue]);
    // Nothing said: the marker stays; the look gives up at its settle.
    NSString *silent = lookStandIn(@"property lp : (character id 8203)\n"
                                   "on lastPhrase()\n  return my lp\nend lastPhrase\n"
                                   "on output()\n  set my lp to (character id 8203)\nend output\n");
    NSDate *t0 = [NSDate date];
    d = [real call:@"look" of:silent with:@[@20, @(PortholeWalkSettleSpeech)] error:&error];
    NSTimeInterval took = -[t0 timeIntervalSinceNow];
    assert(d && error == 0 && ![[d descriptorAtIndex:2] booleanValue] && [[d descriptorAtIndex:4] booleanValue]);
    assert(took >= PortholeWalkSettleSpeech / 1000.0 - 0.1 && took < PortholeWalkSettleSpeech / 1000.0 + 3);
    // Said at once: no waiting.
    NSString *prompt = lookStandIn(@"property lp : \"ready\"\n"
                                   "on lastPhrase()\n  return my lp\nend lastPhrase\n"
                                   "on output()\n  set my lp to (character id 8203)\nend output\n");
    t0 = [NSDate date];
    d = [real call:@"look" of:prompt with:@[@20, @(PortholeWalkSettleKeystroke)] error:&error];
    assert(d && [[d descriptorAtIndex:2] booleanValue] && [[[d descriptorAtIndex:1] stringValue] integerValue] == 5);
    assert(-[t0 timeIntervalSinceNow] < 1);
    // A marker VoiceOver never takes.
    NSString *deaf = lookStandIn(@"property lp : \"ready\"\n"
                                 "on lastPhrase()\n  return my lp\nend lastPhrase\n"
                                 "on output()\nend output\n");
    d = [real call:@"look" of:deaf with:@[@20, @(PortholeWalkSettleSpeech)] error:&error];
    assert(d && [[d descriptorAtIndex:2] booleanValue] && ![[d descriptorAtIndex:4] booleanValue]);
    // A VoiceOver slow to answer each read (0.3 s apiece, never saying anything nor taking the marker)
    // doesn't keep the look past its secs, waits and all: it times out as one slow answer would.
    NSString *slow = lookStandIn(@"property lp : \"\"\n"
                                 "on lastPhrase()\n  delay 0.3\n  return my lp\nend lastPhrase\n"
                                 "on output()\nend output\n");
    t0 = [NSDate date];
    error = 0;
    d = [real call:@"look" of:slow with:@[@2, @(PortholeWalkSettleKeystroke)] error:&error];
    took = -[t0 timeIntervalSinceNow];
    assert(!d && error == -1712 && took < 2 + 1.5);
    for (NSString *source in @[late, silent, prompt, deaf, slow]) [real forget:source];

    // Keystrokes are given longer to speak than moves, catch-ups and menus.
    ActFixture x = actFixture();
    NSString *refusal = nil;
    int signalled = 0;
    NSDictionary *walk = PortholeReaderWalk(x.application, 4242, x.asker, x.vo, @"act", 400, &refusal, &signalled);
    assert(walk && !walk[@"ended"]);
    NSUInteger looks = 0, keyLooks = 0;
    NSString *previous = nil;
    for (NSString *c in x.vo.calls) {
        if ([c isEqual:@"look"]) {
            BOOL key = [previous isEqual:@"keystroke"] || [previous isEqual:@"keycode"];
            assert([x.vo.lookSettles[looks] isEqual:@(key ? PortholeWalkSettleKeystroke : PortholeWalkSettleSpeech)]);
            keyLooks += key;
            looks++;
        }
        previous = c;
    }
    assert(looks == x.vo.lookSettles.count && keyLooks == 9);
    assert(PortholeWalkSettleKeystroke > PortholeWalkSettleSpeech && PortholeWalkSettleSpeech >= 1000);

    // A look whose marker VoiceOver never took leaves the next look unsure what was said since: the
    // step that look is for is slow.
    Fixture f = walkable();
    InProcessAsker *asker = askerFor(f);
    FakeVoiceOver *vo = voiceOverOver(f, asker);
    vo.untaken = @[@"look#2"];   // look#1 is the walk's own catch-up; look#2 the first step's
    walk = PortholeReaderWalk(applicationOf(f), 4242, asker, vo, @"observe", 400, &refusal, &signalled);
    for (NSUInteger i = 0; i < 5; i++) assert([walk[@"steps"][i][@"slow"] isEqual:@(i == 1)]);
    printf("  ok test_a_look_waits_for_late_speech_and_says_whether_its_marker_was_taken\n");
}

// The act walk's keystrokes, Tabs and Escapes go only to the throwaway's viewer: before each, it is
// in front, or brought there once; if it can't be, the walk ends there, saying why.
static void test_act_walk_types_only_while_the_app_is_in_front(void) {
    ActFixture x = actFixture();
    x.vo.frontOnCall = @{@"keystroke#2": @99};
    x.vo.frontStuck = YES;
    NSString *refusal = nil;
    int signalled = 0;
    NSDictionary *walk = PortholeReaderWalk(x.application, 4242, x.asker, x.vo, @"act", 400, &refusal, &signalled);
    assert(walk && [walk[@"restored"] isEqual:@YES] && !x.vo.running);
    assert([walk[@"ended"] isEqual:@"lost-the-front"] && PortholeAccessibilityKnows(@"walk_endings", walk[@"ended"]));
    NSUInteger second = NSNotFound, seen = 0;
    for (NSUInteger i = 0; i < x.vo.calls.count; i++)
        if ([x.vo.calls[i] isEqual:@"keystroke"] && ++seen == 2) { second = i; break; }
    assert(second != NSNotFound);
    NSArray *after = [x.vo.calls subarrayWithRange:NSMakeRange(second + 1, x.vo.calls.count - second - 1)];
    for (NSString *never in @[@"keystroke", @"keycode", @"tab", @"escape", @"perform"]) assert(![after containsObject:never]);
    assert([after containsObject:@"activate 4242"]);
    assert(x.fileMenu.pressed == 0 && x.editMenu.pressed == 0);

    // Brought back by one activate, the walk goes on as before.
    x = actFixture();
    x.vo.frontOnCall = @{@"keystroke#2": @99};
    walk = PortholeReaderWalk(x.application, 4242, x.asker, x.vo, @"act", 400, &refusal, &signalled);
    assert(walk && !walk[@"ended"]);
    NSUInteger typed = 0, tabs = 0;
    for (NSString *c in x.vo.calls) { typed += [c isEqual:@"keystroke"] || [c isEqual:@"keycode"]; tabs += [c isEqual:@"tab"]; }
    assert(typed == 9 && tabs == 5);
    second = NSNotFound; seen = 0;
    for (NSUInteger i = 0; i < x.vo.calls.count; i++)
        if ([x.vo.calls[i] isEqual:@"keystroke"] && ++seen == 2) { second = i; break; }
    assert([x.vo.calls[second + 2] isEqual:@"activate 4242"]);   // after its look, before the next keystroke

    // Lost during the menus: the open menu isn't Escaped into another app.
    x = actFixture();
    x.vo.frontOnCall = @{@"tab#5": @99};
    x.vo.frontStuck = YES;
    walk = PortholeReaderWalk(x.application, 4242, x.asker, x.vo, @"act", 400, &refusal, &signalled);
    assert([walk[@"ended"] isEqual:@"lost-the-front"] && ![x.vo.calls containsObject:@"escape"]);

    // A menu whose press failed opened nothing: no Escape follows it, and no step is made of it.
    x = actFixture();
    x.fileMenu.refuses = YES;
    walk = PortholeReaderWalk(x.application, 4242, x.asker, x.vo, @"act", 400, &refusal, &signalled);
    assert(walk && !walk[@"ended"]);
    NSUInteger escapes = 0, menus = 0;
    for (NSString *c in x.vo.calls) escapes += [c isEqual:@"escape"];
    for (NSDictionary *st in walk[@"steps"]) menus += [st[@"kind"] isEqual:@"menu"];
    assert(escapes == 1 && menus == 1 && x.editMenu.pressed == 1);
    printf("  ok test_act_walk_types_only_while_the_app_is_in_front\n");
}

// One answer slower than 20 s doesn't end the walk: a look is asked again, after a pause, given 60 s;
// a move, keystroke or Tab is not sent again (it was delivered; again would move or type twice), the
// look after it waits. Either way the step says it was slow. Only a second look past its time, or
// VoiceOver gone, ends the walk.
static void test_one_slow_answer_is_waited_for_and_only_a_second_ends_the_walk(void) {
    Fixture f = walkable();
    InProcessAsker *asker = askerFor(f);
    FakeVoiceOver *vo = voiceOverOver(f, asker);
    vo.timeOuts = @[@"look#3"];   // the first look (look#1) is the walk's own, before any move: the second step's
    NSString *refusal = nil;
    int signalled = 0;
    NSDictionary *walk = PortholeReaderWalk(applicationOf(f), 4242, asker, vo, @"observe", 400, &refusal, &signalled);
    assert(walk && !walk[@"ended"] && [walk[@"restored"] isEqual:@YES]);
    assert([stepRefs(walk) isEqual:(@[R(@"send"), R(@"g"), R(@"a"), R(@"b"), R(@"cancel")])]);
    for (NSUInteger i = 0; i < 5; i++) assert([walk[@"steps"][i][@"slow"] isEqual:@(i == 1)]);
    assert([walk[@"steps"][1][@"new_phrase"] isEqual:@YES] && [walk[@"steps"][1][@"phrase_length"] isEqual:@9]);
    NSUInteger asked60 = 0;
    for (NSNumber *t in vo.lookTimeouts) asked60 += [t isEqual:@60];
    assert(asked60 == 1 && [vo.lookTimeouts[2] isEqual:@20] && [vo.lookTimeouts[3] isEqual:@60]);
    assert(PortholeWalkSlowAnswerWithin == 60);

    // A move answered late: not sent again; the step is slow, and the walk goes on as before.
    vo = voiceOverOver(f, asker);
    vo.timeOuts = @[@"move#2"];
    walk = PortholeReaderWalk(applicationOf(f), 4242, asker, vo, @"observe", 400, &refusal, &signalled);
    assert(walk && !walk[@"ended"]);
    assert([stepRefs(walk) isEqual:(@[R(@"send"), R(@"g"), R(@"a"), R(@"b"), R(@"cancel")])]);
    assert(vo.moves == 8);
    for (NSUInteger i = 0; i < 5; i++) assert([walk[@"steps"][i][@"slow"] isEqual:@(i == 1)]);
    NSArray *expected = @[@"follows 0", @"vo on", @"probe", @"activate 4242", @"forget", @"look", @"move", @"look", @"move", @"look",
                          @"into", @"look", @"move", @"look", @"move", @"look", @"out", @"look", @"move", @"look", @"move", @"look",
                          @"follows unset", @"vo off", @"follows unset", @"activate 77", @"forget"];
    assert([vo.calls isEqual:expected]);

    // A keystroke answered late, acting: not typed again.
    ActFixture x = actFixture();
    x.vo.timeOuts = @[@"keystroke#1"];
    walk = PortholeReaderWalk(x.application, 4242, x.asker, x.vo, @"act", 400, &refusal, &signalled);
    assert(walk && !walk[@"ended"]);
    NSUInteger typed = 0;
    for (NSString *c in x.vo.calls) typed += [c isEqual:@"keystroke"];
    assert(typed == 3);
    NSDictionary *first = nil;
    for (NSDictionary *s in walk[@"steps"]) if ([s[@"kind"] isEqual:@"keystroke"]) { first = s; break; }
    assert([first[@"slow"] isEqual:@YES]);

    // Two looks past their time: VoiceOver stopped answering.
    vo = voiceOverOver(f, asker);
    vo.timeOuts = @[@"look#3", @"look#4"];
    walk = PortholeReaderWalk(applicationOf(f), 4242, asker, vo, @"observe", 400, &refusal, &signalled);
    assert([walk[@"ended"] isEqual:@"voiceover-stopped-answering"] && [walk[@"steps"] count] == 1);
    assert([walk[@"restored"] isEqual:@YES] && !vo.running);

    // VoiceOver gone with the look under way: not asked again.
    vo = voiceOverOver(f, asker);
    vo.goneAt = @"look#3";
    walk = PortholeReaderWalk(applicationOf(f), 4242, asker, vo, @"observe", 400, &refusal, &signalled);
    assert([walk[@"ended"] isEqual:@"voiceover-stopped-answering"] && [walk[@"steps"] count] == 1);
    assert(vo.lookTimeouts.count == 3);

    // A look that fails other than by its timeout is not asked again either.
    vo = voiceOverOver(f, asker);
    vo.mute = YES;
    walk = PortholeReaderWalk(applicationOf(f), 4242, asker, vo, @"observe", 400, &refusal, &signalled);
    assert([walk[@"ended"] isEqual:@"voiceover-stopped-answering"] && vo.lookTimeouts.count == 1);
    printf("  ok test_one_slow_answer_is_waited_for_and_only_a_second_ends_the_walk\n");
}

static void test_act_phases_stop_once_voiceover_stops_answering(void) {
    // A press, a move into, a keystroke or a Tab VoiceOver doesn't answer ends the acting there:
    // nothing later is typed, tabbed or opened, and VoiceOver is put back.
    NSDictionary *laterThan[] = {
        @{@"dies": @"perform", @"never": @[@"keystroke", @"keycode", @"tab", @"escape"]},
        @{@"dies": @"into", @"never": @[@"keystroke", @"keycode", @"tab", @"escape"]},
        @{@"dies": @"keystroke", @"never": @[@"keycode", @"tab", @"escape"]},
        @{@"dies": @"tab", @"never": @[@"escape"]},
    };
    for (size_t i = 0; i < sizeof(laterThan) / sizeof(laterThan[0]); i++) {
        ActFixture x = actFixture();
        x.vo.dieAt = laterThan[i][@"dies"];
        NSString *refusal = nil;
        int signalled = 0;
        NSDictionary *walk = PortholeReaderWalk(x.application, 4242, x.asker, x.vo, @"act", 400, &refusal, &signalled);
        assert(walk && [walk[@"restored"] isEqual:@YES] && !x.vo.running);
        assert([walk[@"ended"] isEqual:@"voiceover-stopped-answering"]);
        NSArray *after = callsAfter(x.vo, laterThan[i][@"dies"]);
        for (NSString *never in laterThan[i][@"never"]) assert(![after containsObject:never]);
        assert(![after containsObject:x.vo.dieAt]);   // the phase it died in stopped too
        assert(x.fileMenu.pressed == 0 && x.editMenu.pressed == 0);
    }
    printf("  ok test_act_phases_stop_once_voiceover_stops_answering\n");
}

static void test_act_walk_brings_the_app_back_before_typing_and_tabbing(void) {
    // A press may bring another app to the front; keystrokes and Tabs then go to the app again.
    ActFixture x = actFixture();
    x.vo.frontOnPress = @99;
    NSString *refusal = nil;
    int signalled = 0;
    NSDictionary *walk = PortholeReaderWalk(x.application, 4242, x.asker, x.vo, @"act", 400, &refusal, &signalled);
    assert(walk && [walk[@"restored"] isEqual:@YES]);
    // Each then caught up with what VoiceOver said on coming to it (a look), so that the first
    // keystroke's or Tab's phrase is new only if it differs from that.
    NSUInteger key = [x.vo.calls indexOfObject:@"keystroke"], tab = [x.vo.calls indexOfObject:@"tab"];
    assert(key != NSNotFound && key > 1 && [x.vo.calls[key - 2] isEqual:@"activate 4242"] && [x.vo.calls[key - 1] isEqual:@"look"]);
    assert(tab != NSNotFound && tab > 1 && [x.vo.calls[tab - 2] isEqual:@"activate 4242"] && [x.vo.calls[tab - 1] isEqual:@"look"]);
    printf("  ok test_act_walk_brings_the_app_back_before_typing_and_tabbing\n");
}

static void test_act_walk_presses_types_tabs_and_opens_menus(void) {
    ActFixture x = actFixture();
    Fixture f = x.f;
    InProcessAsker *asker = x.asker;
    FakeVoiceOver *vo = x.vo;
    FakeApplication *application = x.application;
    FakeMenuBarElement *appleMenu = x.appleMenu, *fileMenu = x.fileMenu, *editMenu = x.editMenu;

    NSString *refusal = nil;
    int signalled = 0;
    NSDictionary *walk = PortholeReaderWalk(application, 4242, asker, vo, @"act", 400, &refusal, &signalled);
    assert(walk && !refusal && !signalled && [walk[@"restored"] isEqual:@YES]);

    // Window entered act mode (nothing refused) and pressed 2 kinds: (AXButton, nil) and (AXButton, AXCloseButton).
    NSDictionary *log = PortholeReaderLog(application, asker);
    assert([log[@"stats"][@"refused"] isEqual:@0]);
    assert([[f.view accessibilityAttributeValue:@"PortholeCheckMode"] isEqual:@"act"]);

    NSArray *steps = walk[@"steps"];
    NSMutableArray *kinds = [NSMutableArray array];
    NSMutableArray *pressRefs = [NSMutableArray array];
    NSMutableArray *keySteps = [NSMutableArray array];
    NSMutableArray *tabSteps = [NSMutableArray array];
    NSMutableArray *menuSteps = [NSMutableArray array];
    for (NSDictionary *s in steps) {
        assert(PortholeAccessibilityKnows(@"step_kinds", s[@"kind"]));
        [kinds addObject:s[@"kind"]];
        if ([s[@"kind"] isEqual:@"press"]) [pressRefs addObject:s[@"ref"]];
        if ([s[@"kind"] isEqual:@"keystroke"]) [keySteps addObject:s];
        if ([s[@"kind"] isEqual:@"tab"]) [tabSteps addObject:s];
        if ([s[@"kind"] isEqual:@"menu"]) [menuSteps addObject:s];
    }
    // Typed first, before any press: a press may take the app elsewhere (live, one closed Signal's
    // open conversation, and its composer with it).
    assert([kinds indexOfObject:@"keystroke"] < [kinds indexOfObject:@"press"]);
    // Pressed one element of each (role, subrole): Send and Close, NOT Attach or Cancel.
    assert([pressRefs isEqual:(@[R(@"send"), R(@"close")])]);
    // Keystrokes on text field `b`: "a", "b", "c", Left x3, Right x3 = 9 steps. No Shift-Return: in
    // a field of one line, Return acts (a search box opens its first result) and focus leaves it.
    assert(keySteps.count == 9);
    assert([keySteps[0][@"empty"] isEqual:@YES] && [keySteps[0][@"phrase_length"] isEqual:@0]);
    assert([keySteps[1][@"empty"] isEqual:@NO] && [keySteps[1][@"phrase_length"] isEqual:@4]);
    for (NSDictionary *k in keySteps) assert([k[@"new_phrase"] isEqual:@YES]);
    assert([keySteps[0][@"ref"] isEqual:R(@"b")]);
    // Focus was asked on field `b`.
    BOOL focusedField = NO;
    for (NSDictionary *req in f.client.sent)
        if ([req[@"op"] isEqual:@"focus_element"] && [req[@"ref"] isEqual:R(@"b")]) focusedField = YES;
    assert(focusedField);
    // 5 Tab steps, 2 menu steps (Apple skipped, File + Edit pressed and closed with Escape).
    assert(tabSteps.count == 5);
    assert(menuSteps.count == 2);
    assert(appleMenu.pressed == 0 && fileMenu.pressed == 1 && editMenu.pressed == 1);
    // Before each menu is opened, VoiceOver caught up with (a look), then the menu's own look.
    NSUInteger esc = [vo.calls indexOfObject:@"escape"];
    assert(esc != NSNotFound && esc + 3 < vo.calls.count);
    assert([[vo.calls subarrayWithRange:NSMakeRange(esc - 2, 6)] isEqual:(@[@"look", @"look", @"escape", @"look", @"look", @"escape"])]);

    // Verify exact keystroke/key code AppleScripts and timeout guards.
    NSUInteger ksCount = 0, kcShiftReturn = 0, kcLeft = 0, kcRight = 0, kcTab = 0, kcEsc = 0;
    for (NSString *sc in vo.scripts) {
        if ([sc isEqual:PortholeWalkProbeScript]) continue;
        assert([sc rangeOfString:@"with timeout of 20 seconds"].location != NSNotFound);
        if ([sc rangeOfString:@"keystroke \""].location != NSNotFound) ksCount++;
        if ([sc rangeOfString:@"key code 36 using shift down"].location != NSNotFound) kcShiftReturn++;
        if ([sc rangeOfString:@"key code 123"].location != NSNotFound) kcLeft++;
        if ([sc rangeOfString:@"key code 124"].location != NSNotFound) kcRight++;
        if ([sc rangeOfString:@"key code 48"].location != NSNotFound) kcTab++;
        if ([sc rangeOfString:@"key code 53"].location != NSNotFound) kcEsc++;
    }
    assert(ksCount == 3 && kcShiftReturn == 0 && kcLeft == 3 && kcRight == 3 && kcTab == 5 && kcEsc == 2);

    // Output remains strictly string-free.
    NSString *json = jsonText(walk);
    for (NSString *content in @[@"Send", @"Close", @"Attach", @"Cancel", @"Tools", @"hello", @"Email", @"File", @"Edit", @"\"a\"", @"\"b\"", @"\"c\""])
        assert([json rangeOfString:content].location == NSNotFound);
    printf("  ok test_act_walk_presses_types_tabs_and_opens_menus\n");
}

// A text area (a composer) is typed into with a line break: "a", "b", Shift-Return, "c", Left x3,
// Right x3, in that order.
static void test_a_text_area_gets_a_line_break_between_its_keystrokes(void) {
    ActFixture x = actFixtureWithField(@"AXTextArea");
    NSString *refusal = nil;
    int signalled = 0;
    NSDictionary *walk = PortholeReaderWalk(x.application, 4242, x.asker, x.vo, @"act", 400, &refusal, &signalled);
    assert(walk && !refusal);
    NSUInteger keys = 0;
    for (NSDictionary *s in walk[@"steps"]) keys += [s[@"kind"] isEqual:@"keystroke"];
    assert(keys == 10);
    NSMutableArray *typed = [NSMutableArray array];
    for (NSString *sc in x.vo.scripts) {
        if ([sc rangeOfString:@"keystroke \""].location != NSNotFound) [typed addObject:@"key"];
        else if ([sc rangeOfString:@"key code 36 using shift down"].location != NSNotFound) [typed addObject:@"break"];
    }
    assert([typed isEqual:(@[@"key", @"key", @"break", @"key"])]);
    printf("  ok test_a_text_area_gets_a_line_break_between_its_keystrokes\n");
}

// Through the real AX API, as VoiceOver reads this process's own window.
static int live(void) {
    if (!AXIsProcessTrusted()) {
        printf("test_a11y_reader live: skipped (this process may not use accessibility)\n");
        return 77;
    }
    [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
    [NSApp finishLaunching];
    buildForm();
    linuxSnapshot = @{@"snapshot": linuxNode()};
    Fixture f = served();
    [f.window.nativeWindow orderFront:nil];
    __block NSDictionary *dump = nil;
    __block BOOL done = NO;
    pid_t pid = getpid();
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        @autoreleasepool {
            dump = [PortholeReaderSnapshotOfApp(pid) retain];
        }
        done = YES;
    });
    NSDate *until = [NSDate dateWithTimeIntervalSinceNow:60];
    while (!done && [until timeIntervalSinceNow] > 0) {
        [f.client serveWith:^NSDictionary *(NSDictionary *r) { return serve(r); }];
        [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
    }
    assert(done && dump);
    NSDictionary *w = dump[@"windows"][0];
    assertStringFree(w[@"outside"], vocabulary());
    assert([shape(w[@"outside"]) isEqual:shape(w[@"inside"])]);
    assert([w[@"linux"] isEqual:linuxNode()]);
    [dump release];
    printf("test_a11y_reader live: OK\n");
    return 0;
}

int main(int argc, char *argv[]) {
    [NSApplication sharedApplication];
    @autoreleasepool {
        if (argc > 1 && !strcmp(argv[1], "live")) return live();
        test_ax_values_become_foundation_values();
        test_a_walk_cut_short_keeps_every_path();
        test_the_outside_snapshot_is_the_inside_one();
        test_the_group_is_found_from_the_focused_element_too();
        test_the_linux_snapshot_is_waited_for_10_seconds();
        test_a_slow_walk_still_gets_the_linux_snapshot();
        test_settle_counts_the_outside_elements_and_says_whether_linux_is_pending();
        test_an_app_with_no_porthole_window_is_said_so();
        test_mode_and_log_go_through_the_group();
        test_record_reads_each_windows_records_and_size();
        test_the_cursor_is_placed_by_its_bounds();
        test_the_walk_goes_depth_first_and_records_what_voiceover_asked_at_each_step();
        test_the_walk_on_the_wire_is_the_committed_sample_the_report_validates();
        test_a_locked_screen_or_voiceover_closed_to_applescript_is_refused_first();
        test_a_step_that_throws_still_puts_voiceover_back();
        test_sigint_stops_the_walk_within_its_move_and_puts_voiceover_back();
        test_a_slow_voiceover_is_put_back_within_the_time_allowed();
        test_the_walk_stops_at_its_step_limit_or_when_voiceover_stops_answering();
        test_a_cursor_with_no_bounds_does_not_end_the_walk();
        test_voiceover_is_left_to_settle_before_it_is_probed();
        test_a_voiceover_that_never_answers_ends_the_walk_saying_so();
        test_a_step_where_voiceover_said_nothing_new_is_told_apart();
        test_one_slow_answer_is_waited_for_and_only_a_second_ends_the_walk();
        test_the_walk_handles_trailing_containers();
        test_the_walk_skips_entering_a_container_when_voiceover_refuses();
        test_act_walk_presses_types_tabs_and_opens_menus();
        test_a_text_area_gets_a_line_break_between_its_keystrokes();
        test_act_phases_stop_once_voiceover_stops_answering();
        test_act_walk_brings_the_app_back_before_typing_and_tabbing();
        test_act_walk_types_only_while_the_app_is_in_front();
        test_a_look_waits_for_late_speech_and_says_whether_its_marker_was_taken();
        test_a_walk_told_to_stop_with_a_menu_open_is_put_back_in_time();
    }
    printf("test_a11y_reader: OK\n");
    return 0;
}
