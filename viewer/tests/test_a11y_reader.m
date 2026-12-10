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

// The application element: its windows.
@interface FakeApplication : NSObject
@property(retain) NSArray *windows;
@property(retain) id focused;
@end
@implementation FakeApplication
- (void)dealloc { [_windows release]; [_focused release]; [super dealloc]; }
- (NSArray *)accessibilityAttributeNames {
    return @[NSAccessibilityRoleAttribute, NSAccessibilityWindowsAttribute, NSAccessibilityFocusedUIElementAttribute];
}
- (id)accessibilityAttributeValue:(NSString *)attribute {
    if ([attribute isEqual:NSAccessibilityRoleAttribute]) return NSAccessibilityApplicationRole;
    if ([attribute isEqual:NSAccessibilityWindowsAttribute]) return _windows ?: @[];
    if ([attribute isEqual:NSAccessibilityFocusedUIElementAttribute]) return _focused;
    return nil;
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

// VoiceOver and the Mac as the walk drives them: records each call; a move runs onMove (VoiceOver
// asking the window what it is on), a look answers onLook.
@interface FakeVoiceOver : NSObject <PortholeVoiceOverDriving>
@property(assign) BOOL locked, allowed, running;
@property(retain) id follows;
@property(retain) NSNumber *front;
@property(readonly) NSMutableArray *calls, *scripts;
@property(readonly) NSUInteger moves;
@property(copy) void (^onMove)(NSUInteger n);
@property(copy) NSAppleEventDescriptor *(^onLook)(NSUInteger n);
@property(copy) void (^onStart)(void);
@property(assign) double cpu;
@end
@implementation FakeVoiceOver
- (instancetype)init {
    if ((self = [super init])) {
        _calls = [[NSMutableArray alloc] init];
        _scripts = [[NSMutableArray alloc] init];
        _allowed = YES;
        _front = [@77 retain];
    }
    return self;
}
- (void)dealloc {
    [_follows release]; [_front release]; [_calls release]; [_scripts release];
    [_onMove release]; [_onLook release]; [_onStart release];
    [super dealloc];
}
- (BOOL)screenLocked { return _locked; }
- (BOOL)appleScriptAllowed { return _allowed; }
- (BOOL)voiceOverRunning { return _running; }
- (BOOL)setVoiceOverRunning:(BOOL)running {
    [_calls addObject:running ? @"vo on" : @"vo off"];
    _running = running;
    if (running && _onStart) _onStart();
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
    self.front = pid;
}
- (NSAppleEventDescriptor *)run:(NSString *)source {
    [_scripts addObject:source];
    if ([source isEqual:PortholeWalkMoveScript]) {
        [_calls addObject:@"move"];
        _moves++;
        if (_onMove) _onMove(_moves);
        return [NSAppleEventDescriptor nullDescriptor];
    }
    if ([source isEqual:PortholeWalkLookScript]) {
        [_calls addObject:@"look"];
        return _onLook ? _onLook(_moves) : nil;
    }
    [_calls addObject:@"script"];
    return nil;
}
- (double)cpuMillisecondsOf:(pid_t)pid { (void)pid; return _cpu; }
@end

// What a look answers: {length of the last phrase, {x1, y1, x2, y2}}.
static NSAppleEventDescriptor *look(SInt32 length, NSRect r) {
    NSAppleEventDescriptor *bounds = [NSAppleEventDescriptor listDescriptor];
    double edges[4] = {NSMinX(r), NSMinY(r), NSMaxX(r), NSMaxY(r)};
    for (int i = 0; i < 4; i++) [bounds insertDescriptor:[NSAppleEventDescriptor descriptorWithInt32:(SInt32)edges[i]] atIndex:i + 1];
    NSAppleEventDescriptor *list = [NSAppleEventDescriptor listDescriptor];
    [list insertDescriptor:[NSAppleEventDescriptor descriptorWithInt32:length] atIndex:1];
    [list insertDescriptor:bounds atIndex:2];
    return list;
}

// Three elements, each somewhere of its own.
static Fixture walkable(void) {
    NSMutableDictionary *send = node(@"send", @"AXButton", @"Send", @[]), *cancel = node(@"cancel", @"AXButton", @"Cancel", @[]);
    NSMutableDictionary *t = text(@"t", @"hello");
    send[@"extents"] = @[@10, @20, @100, @30];
    t[@"extents"] = @[@10, @60, @200, @30];
    cancel[@"extents"] = @[@10, @100, @100, @30];
    buildApp(@[@"send", @"t", @"cancel"], @[send, t, cancel]);
    return served();
}

// Each child's frame as the AX API answers it (top left), asked while nothing is logged.
static NSArray *framesOf(Fixture f, InProcessAsker *asker) {
    NSMutableArray *frames = [NSMutableArray array];
    for (NSUInteger i = 0; i < 3; i++) {
        NSPoint p = [[asker valueOf:child(f, i) attribute:NSAccessibilityPositionAttribute] pointValue];
        NSSize s = [[asker valueOf:child(f, i) attribute:NSAccessibilitySizeAttribute] sizeValue];
        [frames addObject:[NSValue valueWithRect:NSMakeRect(p.x, p.y, s.width, s.height)]];
    }
    return frames;
}

// VoiceOver moving through the three children, then stuck on the last: each move asks the element
// its role and title; the phrase is empty on the text field.
static FakeVoiceOver *voiceOverOver(Fixture f, NSArray *frames) {
    FakeVoiceOver *vo = [[[FakeVoiceOver alloc] init] autorelease];
    __block FakeVoiceOver *fake = vo;   // unretained: it owns the blocks
    vo.onStart = ^{ (void)[child(f, 0) accessibilityAttributeValue:NSAccessibilityRoleAttribute]; fakeNow += 0.5; };
    vo.onMove = ^(NSUInteger n) {
        id e = child(f, MIN(n, 3) - 1);
        fakeNow += 0.1;
        (void)[e accessibilityAttributeValue:NSAccessibilityRoleAttribute];
        (void)[e accessibilityAttributeValue:NSAccessibilityTitleAttribute];
        fakeNow += 0.1;
        fake.cpu += 4;
    };
    vo.onLook = ^NSAppleEventDescriptor *(NSUInteger n) {
        NSUInteger i = MIN(n, 3) - 1;
        return look(i == 1 ? 0 : 9, [frames[i] rectValue]);
    };
    return vo;
}

static NSString *jsonText(id object) {
    return [[[NSString alloc] initWithData:[NSJSONSerialization dataWithJSONObject:object options:0 error:NULL]
                                  encoding:NSUTF8StringEncoding] autorelease];
}

static void test_the_walk_records_each_step_and_what_voiceover_asked_there(void) {
    Fixture f = walkable();
    InProcessAsker *asker = askerFor(f);
    NSArray *frames = framesOf(f, asker);
    FakeVoiceOver *vo = voiceOverOver(f, frames);
    vo.follows = @YES;
    FakeApplication *app = applicationOf(f);
    assert(PortholeReaderSetMode(app, asker, @"observe") == 1);   // as porthole check-a11y leaves it
    NSString *refusal = nil;
    int signalled = 0;
    NSDictionary *walk = PortholeReaderWalk(app, 4242, asker, vo, @"observe", 400, &refusal, &signalled);
    assert(walk && !refusal && !signalled);
    assert([[NSSet setWithArray:[walk allKeys]] isEqual:([NSSet setWithArray:@[@"steps", @"restored"]])]);
    assert([walk[@"restored"] isEqual:@YES]);
    NSArray *steps = walk[@"steps"];
    assert(steps.count == 3);   // the three moves that went somewhere; stuck three times, it stopped
    assert(vo.moves == 6);
    NSArray *refs = @[R(@"send"), R(@"t"), R(@"cancel")];
    for (NSUInteger i = 0; i < 3; i++) {
        NSDictionary *s = steps[i];
        assert([[NSSet setWithArray:[s allKeys]] isEqual:([NSSet setWithArray:@[@"n", @"phrase_length", @"empty", @"ref", @"questions", @"cpu_ms"]])]);
        assert([s[@"n"] isEqual:@(i + 1)] && [s[@"ref"] isEqual:refs[i]]);
        assert([s[@"phrase_length"] isEqual:@(i == 1 ? 0 : 9)] && [s[@"empty"] isEqual:@(i == 1)]);
        assert([s[@"cpu_ms"] isEqual:@4]);
        NSArray *qs = s[@"questions"];
        assert(qs.count == 2);   // its own move's questions: none of the stuck moves', none from before
        assert([qs[0][@"q"] isEqual:@"AXRole"] && [qs[1][@"q"] isEqual:@"AXTitle"]);
        for (NSDictionary *q in qs) {
            assert([q[@"ref"] isEqual:refs[i]]);
            assert([[NSSet setWithArray:[q allKeys]] isEqual:([NSSet setWithArray:@[@"t", @"ref", @"q", @"param", @"answer", @"length", @"empty"]])]);
            assert(PortholeAccessibilityKnows(@"log_words", q[@"answer"]));
        }
    }
    // The log started afresh once the walk knew where everything was: its own reading isn't in it.
    assert([PortholeReaderLog(app, asker)[@"log"] count] == 1 + 2 * 6);
    // VoiceOver: following focus off before it starts, the app in front; then all put back.
    NSArray *expected = @[@"follows 0", @"vo on", @"activate 4242", @"move", @"look", @"move", @"look", @"move", @"look",
                          @"move", @"look", @"move", @"look", @"move", @"look", @"vo off", @"follows 1", @"activate 77"];
    assert([vo.calls isEqual:expected]);
    assert(!vo.running && [vo.follows isEqual:@YES]);
    // Observing only moves: nothing performed, typed or interacted with, each script guarded.
    for (NSString *script in vo.scripts) {
        assert([script rangeOfString:@"with timeout of 20 seconds"].location != NSNotFound);
        for (NSString *never in @[@"perform", @"interact", @"keystroke", @"key code", @"click", @"select", @"press"])
            assert([script rangeOfString:never].location == NSNotFound);
    }
    assert([PortholeWalkMoveScript rangeOfString:@"tell vo cursor to move right"].location != NSNotFound);
    NSString *json = jsonText(walk);
    for (NSString *content in @[@"Send", @"Cancel", @"hello", @"Sign In", @"Email"])
        assert([json rangeOfString:content].location == NSNotFound);
    printf("  ok test_the_walk_records_each_step_and_what_voiceover_asked_there\n");
}

static void test_a_locked_screen_or_voiceover_closed_to_applescript_is_refused_first(void) {
    Fixture f = walkable();
    InProcessAsker *asker = askerFor(f);
    FakeVoiceOver *vo = voiceOverOver(f, framesOf(f, asker));
    vo.locked = YES;
    NSString *refusal = nil;
    int signalled = 0;
    assert(PortholeReaderWalk(applicationOf(f), 4242, asker, vo, @"observe", 400, &refusal, &signalled) == nil);
    assert([refusal rangeOfString:@"locked"].location != NSNotFound);
    vo.locked = NO;
    vo.allowed = NO;
    refusal = nil;
    assert(PortholeReaderWalk(applicationOf(f), 4242, asker, vo, @"observe", 400, &refusal, &signalled) == nil);
    assert([refusal rangeOfString:@"VoiceOver Utility › General › Allow VoiceOver to be controlled with AppleScript"].location != NSNotFound);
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
    FakeVoiceOver *vo = voiceOverOver(f, framesOf(f, asker));
    vo.running = YES;   // the user's own VoiceOver, its preference unset
    void (^moved)(NSUInteger) = [[vo.onMove copy] autorelease];
    vo.onMove = ^(NSUInteger n) {
        if (n == 2) [NSException raise:@"VoiceOverWentAway" format:@"gone"];
        moved(n);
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
    NSArray *expected = @[@"vo off", @"follows 0", @"vo on", @"activate 4242", @"move", @"look", @"move",
                          @"vo off", @"follows unset", @"vo on", @"activate 77"];
    assert([vo.calls isEqual:expected]);
    assert(vo.running && vo.follows == nil);
    sigaction(SIGINT, NULL, &after);
    assert(after.sa_handler == before.sa_handler);
    printf("  ok test_a_step_that_throws_still_puts_voiceover_back\n");
}

static void test_sigint_stops_the_walk_after_its_step_and_puts_voiceover_back(void) {
    Fixture f = walkable();
    InProcessAsker *asker = askerFor(f);
    FakeVoiceOver *vo = voiceOverOver(f, framesOf(f, asker));
    void (^moved)(NSUInteger) = [[vo.onMove copy] autorelease];
    vo.onMove = ^(NSUInteger n) {
        moved(n);
        if (n == 2) raise(SIGINT);
    };
    signal(SIGINT, SIG_IGN);   // whatever it was before, it is again after
    NSString *refusal = nil;
    int signalled = 0;
    NSDictionary *walk = PortholeReaderWalk(applicationOf(f), 4242, asker, vo, @"observe", 400, &refusal, &signalled);
    assert(signalled == SIGINT);
    assert([walk[@"steps"] count] == 2 && [walk[@"restored"] isEqual:@YES]);
    assert([[vo.calls subarrayWithRange:NSMakeRange(vo.calls.count - 3, 3)] isEqual:(@[@"vo off", @"follows unset", @"activate 77"])]);
    assert(!vo.running && vo.moves == 2);
    struct sigaction now;
    sigaction(SIGINT, NULL, &now);
    assert(now.sa_handler == SIG_IGN);
    signal(SIGINT, SIG_DFL);
    printf("  ok test_sigint_stops_the_walk_after_its_step_and_puts_voiceover_back\n");
}

static void test_the_walk_stops_at_its_step_limit_or_when_voiceover_stops_answering(void) {
    Fixture f = walkable();
    InProcessAsker *asker = askerFor(f);
    FakeVoiceOver *vo = voiceOverOver(f, framesOf(f, asker));
    NSString *refusal = nil;
    int signalled = 0;
    NSDictionary *walk = PortholeReaderWalk(applicationOf(f), 4242, asker, vo, @"observe", 2, &refusal, &signalled);
    assert([walk[@"steps"] count] == 2 && vo.moves == 2);
    vo = voiceOverOver(f, framesOf(f, asker));
    vo.onLook = nil;   // no answer
    walk = PortholeReaderWalk(applicationOf(f), 4242, asker, vo, @"observe", 400, &refusal, &signalled);
    assert([walk[@"steps"] count] == 0 && vo.moves == 1 && [walk[@"restored"] isEqual:@YES] && !vo.running);
    printf("  ok test_the_walk_stops_at_its_step_limit_or_when_voiceover_stops_answering\n");
}

static void test_the_cursor_is_placed_by_its_bounds(void) {
    NSArray *placed = @[@{@"ref": @":1.2/w", @"frame": @[@0, @0, @800, @600], @"depth": @0},
                        @{@"ref": @":1.2/a", @"frame": @[@10, @20, @100, @30], @"depth": @1},
                        @{@"ref": @":1.2/b", @"frame": @[@10, @20, @100, @30], @"depth": @2},
                        @{@"ref": @":1.2/c", @"frame": @[@300, @300, @50, @50], @"depth": @1}];
    assert([PortholeWalkRefAt(placed, NSMakeRect(10.4, 19.6, 100, 30)) isEqual:@":1.2/b"]);   // the deepest that is it
    assert([PortholeWalkRefAt(placed, NSMakeRect(305, 305, 10, 10)) isEqual:@":1.2/c"]);      // the smallest around it
    assert(PortholeWalkRefAt(placed, NSMakeRect(900, 900, 10, 10)) == nil);
    printf("  ok test_the_cursor_is_placed_by_its_bounds\n");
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
        test_an_app_with_no_porthole_window_is_said_so();
        test_mode_and_log_go_through_the_group();
        test_record_reads_each_windows_records_and_size();
        test_the_cursor_is_placed_by_its_bounds();
        test_the_walk_records_each_step_and_what_voiceover_asked_there();
        test_a_locked_screen_or_voiceover_closed_to_applescript_is_refused_first();
        test_a_step_that_throws_still_puts_voiceover_back();
        test_sigint_stops_the_walk_after_its_step_and_puts_voiceover_back();
        test_the_walk_stops_at_its_step_limit_or_when_voiceover_stops_answering();
    }
    printf("test_a11y_reader: OK\n");
    return 0;
}
