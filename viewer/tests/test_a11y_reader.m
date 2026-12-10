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
    }
    printf("test_a11y_reader: OK\n");
    return 0;
}
