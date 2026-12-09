// The viewer's copy of a Linux app's accessibility tree, against a fake client that records what
// it is sent and replies only when the test says, in whatever order the test says.
#import <Foundation/Foundation.h>
#import "PortholeAccessibilityMirror.h"
#include <assert.h>
#include <stdio.h>
#include <mach/mach.h>

// This thread's CPU seconds: what the code spent, whatever else the machine is running.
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

@interface FakeClient : NSObject <PortholeAccessibilitySending>
@property(readonly) NSMutableArray *sent;      // request bodies, in order
@property(readonly) NSMutableArray *replies;   // their reply blocks
@end
@implementation FakeClient
- (instancetype)init {
    if ((self = [super init])) {
        _sent = [[NSMutableArray alloc] init];
        _replies = [[NSMutableArray alloc] init];
    }
    return self;
}
- (void)dealloc { [_sent release]; [_replies release]; [super dealloc]; }
- (void)send:(NSDictionary *)body reply:(void (^)(NSDictionary *))reply {
    [_sent addObject:body];
    [_replies addObject:[[reply copy] autorelease]];
}
- (void)answer:(NSUInteger)i with:(NSDictionary *)reply {
    void (^block)(NSDictionary *) = _replies[i];
    block(reply);
}
- (NSDictionary *)last { return _sent.lastObject; }
@end

static NSArray *Showing(void) { return @[@"enabled", @"showing"]; }

// A record as `subtree` sends it.
static NSDictionary *Rec(NSString *ref, NSString *role, NSString *label, NSArray *extents,
                         NSArray *children, NSString *parent) {
    NSMutableDictionary *r = [NSMutableDictionary dictionaryWithDictionary:@{
        @"ref": ref, @"role": role, @"label": label ?: [NSNull null], @"extents": extents,
        @"states": Showing(), @"actions": @[], @"children": children, @"atspi_role": @"panel"}];
    r[@"parent"] = parent ?: (id)[NSNull null];
    return r;
}

static NSDictionary *Subtree(NSArray *records, BOOL truncated) {
    return @{@"records": records, @"truncated": @(truncated)};
}

typedef struct { PortholeAccessibilityMirror *mirror; FakeClient *client; NSMutableArray *changes; } Fixture;

static NSTimeInterval fakeNow;

static Fixture make(void) {
    Fixture f;
    f.client = [[[FakeClient alloc] init] autorelease];
    f.mirror = [[[PortholeAccessibilityMirror alloc] initWithClient:f.client] autorelease];
    f.changes = [NSMutableArray array];
    NSMutableArray *changes = f.changes;
    f.mirror.changed = ^(NSString *ref, NSString *what) { [changes addObject:[NSString stringWithFormat:@"%@ %@", ref, what]]; };
    fakeNow = 100;
    f.mirror.clock = ^NSTimeInterval { return fakeNow; };
    return f;
}

// W (0,0,100,100) holding A (10,10,50,50) holding C, and B; warmed and answered in full.
static Fixture warmed(void) {
    Fixture f = make();
    [f.mirror warmWindow:@"w"];
    [f.client answer:0 with:Subtree(@[
        Rec(@"w", @"AXGroup", @"Title", @[@0, @0, @100, @100], @[@"a", @"b"], nil),
        Rec(@"a", @"AXGroup", nil, @[@10, @10, @50, @50], @[@"c"], @"w"),
        Rec(@"b", @"AXButton", @"OK", @[@70, @70, @20, @20], @[], @"w"),
        Rec(@"c", @"AXButton", @"Go", @[@20, @20, @10, @10], @[], @"a")], NO)];
    return f;
}

static void test_warm_window_fills_records(void) {
    Fixture f = make();
    [f.mirror warmWindow:@"w"];
    assert(f.client.sent.count == 1);
    assert([f.client.sent[0] isEqual:(@{@"op": @"subtree", @"ref": @"w", @"limit": @2000})]);
    [f.client answer:0 with:Subtree(@[
        Rec(@"w", @"AXGroup", @"Title", @[@0, @0, @100, @100], @[@"a", @"hidden", @"b"], nil),
        Rec(@"a", @"AXGroup", nil, @[@10, @10, @50, @50], @[@"c"], @"w"),
        Rec(@"b", @"AXButton", @"OK", @[@70, @70, @20, @20], @[], @"w"),
        Rec(@"c", @"AXButton", @"Go", @[@20, @20, @10, @10], @[], @"a")], NO)];
    assert([[f.mirror recordFor:@"b"][@"label"] isEqual:@"OK"]);
    assert([[f.mirror recordFor:@"c"][@"role"] isEqual:@"AXButton"]);
    assert([f.mirror recordFor:@"c"][@"children"] == nil);   // the mirror keeps those itself
    // A complete walk leaves out what isn't showing.
    assert([[f.mirror childrenOf:@"w"] isEqual:(@[@"a", @"b"])]);
    assert([[f.mirror childrenOf:@"a"] isEqual:@[@"c"]]);
    assert([[f.mirror childrenOf:@"c"] isEqual:@[]]);
    assert(f.client.sent.count == 1);
    printf("  ok test_warm_window_fills_records\n");
}

static void test_warm_continues_under_a_partial_reply(void) {
    Fixture f = make();
    [f.mirror warmWindow:@"w"];
    [f.client answer:0 with:Subtree(@[
        Rec(@"w", @"AXGroup", nil, @[@0, @0, @100, @100], @[@"a", @"b"], nil),
        Rec(@"a", @"AXGroup", nil, @[@10, @10, @50, @50], @[], @"w")], YES)];
    assert(f.client.sent.count == 2);
    // It goes on under what it never got to, not from the top again: a slow app's warm-up would
    // spend each round on what it already has.
    assert([f.client.sent[1] isEqual:(@{@"op": @"subtree", @"ref": @"b", @"limit": @1990})]);
    [f.client answer:1 with:Subtree(@[Rec(@"b", @"AXGroup", nil, @[@60, @10, @30, @30], @[], @"w")], NO)];
    assert([f.mirror recordFor:@"b"] != nil);
    assert([f.mirror recordFor:@"a"] != nil);
    assert(f.client.sent.count == 2);
    printf("  ok test_warm_continues_under_a_partial_reply\n");
}

static void test_warm_window_once_at_a_time(void) {
    Fixture f = make();
    [f.mirror warmWindow:@"w"];
    [f.mirror warmWindow:@"w"];
    assert(f.client.sent.count == 1);
    [f.client answer:0 with:nil];   // timed out: the next warm-up starts over
    [f.mirror warmWindow:@"w"];
    assert(f.client.sent.count == 2);
    assert([f.client.last isEqual:(@{@"op": @"subtree", @"ref": @"w", @"limit": @2000})]);
    printf("  ok test_warm_window_once_at_a_time\n");
}

static void test_miss_returns_nil_and_queues_one_fetch(void) {
    Fixture f = make();
    [f.mirror warmWindow:@"w"];
    // Partial: b is listed, its record never came.
    [f.client answer:0 with:Subtree(@[
        Rec(@"w", @"AXGroup", nil, @[@0, @0, @100, @100], @[@"a", @"b"], nil),
        Rec(@"a", @"AXGroup", nil, @[@10, @10, @50, @50], @[], @"w")], YES)];
    [f.client answer:1 with:nil];   // the continuation timed out
    NSUInteger before = f.client.sent.count;
    assert([f.mirror recordFor:@"b"] == nil);
    assert([f.mirror recordFor:@"b"] == nil);
    assert(f.client.sent.count == before + 1);
    assert([f.client.last isEqual:(@{@"op": @"element", @"ref": @"b"})]);
    [f.client answer:before with:@{@"element": Rec(@"b", @"AXButton", @"OK", @[@60, @60, @10, @10], @[], nil)}];
    assert([[f.mirror recordFor:@"b"][@"label"] isEqual:@"OK"]);
    // Children not held: one fetch below, however often asked.
    assert([f.mirror childrenOf:@"b"] == nil);
    assert([f.mirror childrenOf:@"b"] == nil);
    assert(f.client.sent.count == before + 2);
    assert([f.client.last isEqual:(@{@"op": @"subtree", @"ref": @"b", @"limit": @200})]);
    // Not showing: nothing below it, and asked no more.
    [f.client answer:before + 1 with:Subtree(@[], NO)];
    assert([[f.mirror childrenOf:@"b"] isEqual:@[]]);
    assert(f.client.sent.count == before + 2);
    // A ref the mirror never heard of isn't asked about.
    assert([f.mirror recordFor:@"nowhere"] == nil);
    assert([f.mirror childrenOf:@"nowhere"] == nil);
    assert(f.client.sent.count == before + 2);
    printf("  ok test_miss_returns_nil_and_queues_one_fetch\n");
}

static void test_reply_for_removed_node_is_dropped(void) {
    Fixture f = make();
    [f.mirror warmWindow:@"w"];
    [f.client answer:0 with:Subtree(@[Rec(@"w", @"AXGroup", nil, @[@0, @0, @100, @100], @[@"x"], nil)], YES)];
    assert(f.client.sent.count == 2);   // continuing under x
    assert([f.mirror recordFor:@"x"] == nil);
    assert(f.client.sent.count == 3);   // x's record, on its way
    [f.mirror applyEvent:@{@"event": @"children", @"ref": @"w"}];
    assert(f.client.sent.count == 4);
    assert([f.client.last isEqual:(@{@"op": @"subtree", @"ref": @"w", @"limit": @200})]);
    [f.client answer:3 with:Subtree(@[
        Rec(@"w", @"AXGroup", nil, @[@0, @0, @100, @100], @[@"y"], nil),
        Rec(@"y", @"AXGroup", nil, @[@0, @0, @10, @10], @[], @"w")], NO)];
    assert([f.changes containsObject:@"x destroyed"]);
    [f.client answer:2 with:@{@"element": Rec(@"x", @"AXButton", @"Ghost", @[@0, @0, @1, @1], @[], @"w")}];
    [f.client answer:1 with:Subtree(@[Rec(@"x", @"AXButton", @"Ghost", @[@0, @0, @1, @1], @[], @"w")], NO)];
    assert([f.mirror recordFor:@"x"] == nil);
    assert([f.mirror childrenOf:@"x"] == nil);
    assert(![[f.mirror childrenOf:@"w"] containsObject:@"x"]);
    assert(f.client.sent.count == 4);   // x is no one's child: nothing to ask
    printf("  ok test_reply_for_removed_node_is_dropped\n");
}

static void test_gone_reply_removes_the_node(void) {
    Fixture f = make();
    [f.mirror warmWindow:@"w"];
    [f.client answer:0 with:Subtree(@[Rec(@"w", @"AXGroup", nil, @[@0, @0, @100, @100], @[@"x"], nil)], YES)];
    [f.client answer:1 with:nil];
    assert([f.mirror recordFor:@"x"] == nil);
    [f.client answer:2 with:@{@"gone": @YES}];
    assert([[f.mirror childrenOf:@"w"] isEqual:@[]]);
    assert([f.changes containsObject:@"x destroyed"]);
    assert([f.changes containsObject:@"w children"]);
    printf("  ok test_gone_reply_removes_the_node\n");
}

static void test_children_event_refetches_parent(void) {
    Fixture f = warmed();
    [f.changes removeAllObjects];
    [f.mirror applyEvent:@{@"event": @"children", @"ref": @"a"}];
    assert(f.client.sent.count == 2);
    assert([f.client.last isEqual:(@{@"op": @"subtree", @"ref": @"a", @"limit": @200})]);
    [f.client answer:1 with:Subtree(@[
        Rec(@"a", @"AXGroup", nil, @[@10, @10, @50, @50], @[@"c", @"d"], @"w"),
        Rec(@"c", @"AXButton", @"Go", @[@20, @20, @10, @10], @[], @"a"),
        Rec(@"d", @"AXButton", @"Stop", @[@40, @20, @10, @10], @[], @"a")], NO)];
    assert([[f.mirror childrenOf:@"a"] isEqual:(@[@"c", @"d"])]);
    assert([[f.mirror recordFor:@"d"][@"label"] isEqual:@"Stop"]);
    assert([f.changes containsObject:@"a children"]);
    assert([f.changes containsObject:@"d created"]);
    assert(![f.changes containsObject:@"c created"]);
    // Children of an element nobody holds: nothing to refetch.
    [f.mirror applyEvent:@{@"event": @"children", @"ref": @"elsewhere"}];
    assert(f.client.sent.count == 2);
    printf("  ok test_children_event_refetches_parent\n");
}

static void test_hit_picks_deepest_showing(void) {
    Fixture f = make();
    [f.mirror warmWindow:@"w"];
    NSMutableDictionary *cover = [[Rec(@"h", @"AXGroup", nil, @[@0, @0, @100, @100], @[], @"w") mutableCopy] autorelease];
    cover[@"states"] = @[@"enabled"];   // not showing
    [f.client answer:0 with:Subtree(@[
        Rec(@"w", @"AXGroup", nil, @[@0, @0, @100, @100], @[@"a", @"h"], nil),
        Rec(@"a", @"AXGroup", nil, @[@10, @10, @50, @50], @[@"b"], @"w"),
        cover,
        Rec(@"b", @"AXButton", @"OK", @[@20, @20, @10, @10], @[], @"a")], NO)];
    NSUInteger before = f.client.sent.count;
    assert([[f.mirror hitRef:NSMakePoint(25, 25) inWindow:@"w"] isEqual:@"b"]);
    assert([[f.mirror hitRef:NSMakePoint(12, 12) inWindow:@"w"] isEqual:@"a"]);
    assert([[f.mirror hitRef:NSMakePoint(90, 90) inWindow:@"w"] isEqual:@"w"]);
    assert([f.mirror hitRef:NSMakePoint(25, 25) inWindow:@"unheld"] == nil);
    assert(f.client.sent.count == before);
    printf("  ok test_hit_picks_deepest_showing\n");
}

static void test_hit_queues_fetch_below_unheld(void) {
    Fixture f = make();
    [f.mirror warmWindow:@"w"];
    [f.client answer:0 with:Subtree(@[
        Rec(@"w", @"AXGroup", nil, @[@0, @0, @100, @100], @[@"a"], nil),
        Rec(@"a", @"AXGroup", nil, @[@10, @10, @50, @50], @[@"b"], @"w")], YES)];
    [f.client answer:1 with:nil];   // the continuation timed out: b's record isn't held
    NSUInteger before = f.client.sent.count;
    assert([[f.mirror hitRef:NSMakePoint(25, 25) inWindow:@"w"] isEqual:@"a"]);
    assert(f.client.sent.count == before + 1);
    assert([f.client.last isEqual:(@{@"op": @"subtree", @"ref": @"a", @"limit": @200})]);
    assert([[f.mirror hitRef:NSMakePoint(25, 25) inWindow:@"w"] isEqual:@"a"]);
    assert(f.client.sent.count == before + 1);
    [f.client answer:before with:Subtree(@[
        Rec(@"a", @"AXGroup", nil, @[@10, @10, @50, @50], @[@"b"], @"w"),
        Rec(@"b", @"AXButton", @"OK", @[@20, @20, @10, @10], @[], @"a")], NO)];
    assert([[f.mirror hitRef:NSMakePoint(25, 25) inWindow:@"w"] isEqual:@"b"]);
    printf("  ok test_hit_queues_fetch_below_unheld\n");
}

static NSString *const OKPath = @"frame/push button[0]=OK";

// A saved node's ref: its window's, and its path.
static NSString *SavedIn(NSString *window, NSString *path) { return [NSString stringWithFormat:@"p:%@:%@", window, path]; }
static NSString *Saved(NSString *path) { return SavedIn(@"w", path); }

static Fixture provisional(void) {
    Fixture f = make();
    [f.mirror loadProvisional:@[
        @{@"path": @"frame", @"role": @"AXGroup", @"subrole": [NSNull null], @"label": [NSNull null],
          @"frame": @[@0, @0, @100, @100], @"children": @[OKPath, @"frame/label[0]"]},
        @{@"path": OKPath, @"role": @"AXButton", @"subrole": [NSNull null], @"label": @"OK",
          @"frame": @[@10, @10, @20, @20], @"children": @[]},
        @{@"path": @"frame/label[0]", @"role": @"AXStaticText", @"subrole": [NSNull null], @"label": [NSNull null],
          @"frame": @[@40, @10, @20, @20], @"children": @[]}] forWindow:@"w"];
    return f;
}

static void test_provisional_confirm_swaps_ref(void) {
    Fixture f = provisional();
    NSString *ok = Saved(OKPath);
    assert([f.mirror isProvisional:ok]);
    assert([f.mirror isProvisional:@"w"]);
    assert([[f.mirror childrenOf:@"w"] isEqual:(@[ok, Saved(@"frame/label[0]")])]);
    assert([[f.mirror recordFor:ok][@"label"] isEqual:@"OK"]);
    assert([[f.mirror hitRef:NSMakePoint(15, 15) inWindow:@"w"] isEqual:ok]);
    assert(f.client.sent.count == 0);
    [f.mirror applyEvent:@{@"event": @"confirm", @"window": @"w", @"path": @"frame", @"ref": @"w",
                           @"record": Rec(@"w", @"AXGroup", @"Title", @[@0, @0, @100, @100], @[@"app/1", @"app/2"], nil)}];
    assert(![f.mirror isProvisional:@"w"]);
    assert([[f.mirror recordFor:@"w"][@"label"] isEqual:@"Title"]);
    [f.mirror applyEvent:@{@"event": @"confirm", @"window": @"w", @"path": OKPath, @"ref": @"app/1",
                           @"record": Rec(@"app/1", @"AXButton", @"OK", @[@11, @10, @20, @20], @[], @"w")}];
    assert(![f.mirror isProvisional:ok]);
    assert([[f.mirror liveRefFor:ok] isEqual:@"app/1"]);
    assert([[f.mirror liveRefFor:@"app/1"] isEqual:@"app/1"]);
    assert([[f.mirror recordFor:ok][@"ref"] isEqual:@"app/1"]);
    assert([[f.mirror recordFor:@"app/1"][@"extents"] isEqual:(@[@11, @10, @20, @20])]);
    assert([[f.mirror hitRef:NSMakePoint(15, 15) inWindow:@"w"] isEqual:@"app/1"]);
    assert([f.changes containsObject:@"app/1 frame"]);
    for (NSString *change in f.changes) assert(![change hasSuffix:@" destroyed"]);
    [f.mirror applyEvent:@{@"event": @"confirm", @"window": @"w", @"path": OKPath, @"ref": @"app/1",
                           @"record": Rec(@"app/1", @"AXButton", @"OK", @[@11, @10, @20, @20], @[], @"w")}];   // again: no change
    assert([[f.mirror recordFor:@"app/1"][@"label"] isEqual:@"OK"]);
    [f.mirror applyEvent:@{@"event": @"confirm", @"window": @"w", @"path": @"frame/label[0]", @"ref": @"app/2",
                           @"record": Rec(@"app/2", @"AXStaticText", @"Name", @[@40, @10, @20, @20], @[], @"w")}];
    assert([[f.mirror childrenOf:@"w"] isEqual:(@[@"app/1", @"app/2"])]);
    assert(![f.mirror isProvisional:@"app/2"]);
    printf("  ok test_provisional_confirm_swaps_ref\n");
}

// A saved node confirmed under another parent than the saved one leaves the saved parent's list,
// which is reported changed, so what was kept of it goes.
static void test_a_node_confirmed_elsewhere_leaves_its_saved_parent(void) {
    Fixture f = make();
    NSString *panelPath = @"frame/panel[0]", *okPath = @"frame/panel[0]/push button[0]=OK";
    [f.mirror loadProvisional:@[
        @{@"path": @"frame", @"role": @"AXGroup", @"subrole": [NSNull null], @"label": [NSNull null],
          @"frame": @[@0, @0, @100, @100], @"children": @[panelPath]},
        @{@"path": panelPath, @"role": @"AXGroup", @"subrole": [NSNull null], @"label": [NSNull null],
          @"frame": @[@0, @0, @100, @100], @"children": @[okPath]},
        @{@"path": okPath, @"role": @"AXButton", @"subrole": [NSNull null], @"label": @"OK",
          @"frame": @[@10, @10, @20, @20], @"children": @[]}] forWindow:@"w"];
    [f.changes removeAllObjects];
    [f.mirror applyEvent:@{@"event": @"confirm", @"window": @"w", @"path": okPath, @"ref": @"app/1",
                           @"record": Rec(@"app/1", @"AXButton", @"OK", @[@10, @10, @20, @20], @[], @"w")}];
    assert([[f.mirror parentOf:@"app/1"] isEqual:@"w"]);
    assert(![[f.mirror heldChildrenOf:Saved(panelPath)] containsObject:@"app/1"]);
    assert(![[f.mirror heldChildrenOf:Saved(panelPath)] containsObject:Saved(okPath)]);
    assert([f.changes containsObject:[Saved(panelPath) stringByAppendingString:@" children"]]);
    printf("  ok test_a_node_confirmed_elsewhere_leaves_its_saved_parent\n");
}

static void test_provisional_gone_removes_and_reports_destroyed(void) {
    Fixture f = provisional();
    NSString *ok = Saved(OKPath);
    [f.mirror applyEvent:@{@"event": @"confirm", @"window": @"w", @"path": OKPath, @"ref": [NSNull null], @"record": [NSNull null]}];
    assert([f.mirror recordFor:ok] == nil);
    assert(![f.mirror isProvisional:ok]);
    assert([[f.mirror childrenOf:@"w"] isEqual:@[Saved(@"frame/label[0]")]]);
    assert([f.changes containsObject:[ok stringByAppendingString:@" destroyed"]]);
    assert([f.changes containsObject:@"w children"]);
    assert([[f.mirror hitRef:NSMakePoint(15, 15) inWindow:@"w"] isEqual:@"w"]);
    assert(f.client.sent.count == 0);
    printf("  ok test_provisional_gone_removes_and_reports_destroyed\n");
}

static void test_provisional_ignored_once_live(void) {
    Fixture f = warmed();
    [f.mirror loadProvisional:@[
        @{@"path": @"frame", @"role": @"AXGroup", @"frame": @[@0, @0, @100, @100], @"children": @[OKPath]},
        @{@"path": OKPath, @"role": @"AXButton", @"label": @"OK", @"frame": @[@10, @10, @20, @20], @"children": @[]}]
                    forWindow:@"w"];
    assert([[f.mirror childrenOf:@"w"] isEqual:(@[@"a", @"b"])]);
    assert(![f.mirror isProvisional:@"w"]);
    printf("  ok test_provisional_ignored_once_live\n");
}

static NSArray *SavedOK(void) {
    return @[@{@"path": @"frame", @"role": @"AXGroup", @"frame": @[@0, @0, @100, @100], @"children": @[OKPath]},
             @{@"path": OKPath, @"role": @"AXButton", @"label": @"OK", @"frame": @[@10, @10, @20, @20], @"children": @[]}];
}

// Two windows of one role (a main window and a compose window) match saved structure with the
// same paths: each holds its own saved nodes, and each window's confirms reach only its own.
static void test_two_windows_with_the_same_saved_paths_stay_apart(void) {
    Fixture f = make();
    [f.mirror loadProvisional:SavedOK() forWindow:@"w"];
    [f.mirror loadProvisional:SavedOK() forWindow:@"w2"];
    NSString *ok1 = [f.mirror childrenOf:@"w"][0], *ok2 = [f.mirror childrenOf:@"w2"][0];
    assert(![ok1 isEqual:ok2]);
    [f.mirror applyEvent:@{@"event": @"confirm", @"window": @"w", @"path": OKPath, @"ref": @"app/1",
                           @"record": Rec(@"app/1", @"AXButton", @"OK", @[@10, @10, @20, @20], @[], @"w")}];
    assert([[f.mirror liveRefFor:ok1] isEqual:@"app/1"]);
    // Window 2's is still its own saved node, not window 1's live one.
    assert([f.mirror isProvisional:ok2]);
    assert([[f.mirror liveRefFor:ok2] isEqual:ok2]);
    assert([[f.mirror windowOf:ok2] isEqual:@"w2"]);
    [f.mirror applyEvent:@{@"event": @"confirm", @"window": @"w2", @"path": OKPath, @"ref": @"app/2",
                           @"record": Rec(@"app/2", @"AXButton", @"OK", @[@10, @10, @20, @20], @[], @"w2")}];
    assert([[f.mirror liveRefFor:ok2] isEqual:@"app/2"]);
    assert([[f.mirror childrenOf:@"w"] isEqual:@[@"app/1"]]);
    assert([[f.mirror childrenOf:@"w2"] isEqual:@[@"app/2"]]);
    assert([[f.mirror windowOf:@"app/2"] isEqual:@"w2"]);
    // A confirm that names no window can't say whose node it is: it changes nothing.
    [f.mirror loadProvisional:SavedOK() forWindow:@"w3"];
    NSString *ok3 = [f.mirror childrenOf:@"w3"][0];
    [f.mirror applyEvent:@{@"event": @"confirm", @"path": OKPath, @"ref": @"app/3",
                           @"record": Rec(@"app/3", @"AXButton", @"OK", @[@10, @10, @20, @20], @[], @"w3")}];
    assert([f.mirror isProvisional:ok3]);
    printf("  ok test_two_windows_with_the_same_saved_paths_stay_apart\n");
}

static NSDictionary *FocusEvent(NSString *ref, NSArray *extents) {
    NSMutableDictionary *e = [[Rec(ref, @"AXMenuItem", @"Item", extents, @[], nil) mutableCopy] autorelease];
    [e removeObjectForKey:@"children"]; [e removeObjectForKey:@"parent"];
    e[@"event"] = @"focus";
    return e;
}

// The connection to the service dropped and was dialed again: what the app did in the gap was
// never told. Saved nodes are reported destroyed (their elements drop the actions they held); what
// was held of the app stays until the app's answers replace it (N3: in the seventh run a reconnect
// left the chat list out for four minutes); each window held is warmed again from the app, and
// the focus is asked for again.
static void test_reset_keeps_what_is_held_and_warms_again(void) {
    Fixture f = warmed();
    [f.mirror loadProvisional:SavedOK() forWindow:@"w2"];
    [f.mirror applyEvent:FocusEvent(@"b", @[@70, @70, @20, @20])];
    NSString *ok2 = SavedIn(@"w2", OKPath);
    [f.mirror refreshFramesOfWindow:@"w"];   // still on its way at the reset
    NSUInteger extents = f.client.sent.count - 1, before = f.client.sent.count;
    [f.changes removeAllObjects];
    [f.mirror applyEvent:@{@"event": @"reset"}];
    assert([f.changes containsObject:[ok2 stringByAppendingString:@" destroyed"]]);
    assert(![f.mirror isProvisional:ok2] && [f.mirror recordFor:ok2] == nil);
    assert([f.mirror recordFor:@"a"] != nil && [[f.mirror childrenOf:@"a"] isEqual:@[@"c"]]);
    assert(![f.changes containsObject:@"a destroyed"] && ![f.changes containsObject:@"w children"]);
    NSArray *asked = [f.client.sent subarrayWithRange:NSMakeRange(before, f.client.sent.count - before)];
    assert([asked containsObject:(@{@"op": @"subtree", @"ref": @"w", @"limit": @2000})]);
    assert([asked containsObject:(@{@"op": @"subtree", @"ref": @"w2", @"limit": @2000})]);
    assert([asked containsObject:@{@"op": @"focus"}]);
    // A reply to something asked before the reset is dropped.
    [f.client answer:extents with:@{@"extents": @{@"w": @[@1, @1, @1, @1]}}];
    assert(![f.changes containsObject:@"w frame"]);
    // A late confirm for a saved node is ignored.
    [f.mirror applyEvent:@{@"event": @"confirm", @"window": @"w2", @"path": OKPath, @"ref": @"app/1",
                           @"record": Rec(@"app/1", @"AXButton", @"OK", @[@10, @10, @20, @20], @[], @"w2")}];
    assert([f.mirror recordFor:@"app/1"] == nil);
    // The warm-up refills the window.
    NSUInteger warm = [f.client.sent indexOfObject:@{@"op": @"subtree", @"ref": @"w", @"limit": @2000}
                                           inRange:NSMakeRange(before, f.client.sent.count - before)];
    [f.client answer:warm with:Subtree(@[
        Rec(@"w", @"AXGroup", @"Title", @[@0, @0, @100, @100], @[@"b"], nil),
        Rec(@"b", @"AXButton", @"OK", @[@70, @70, @20, @20], @[], @"w")], NO)];
    assert([[f.mirror childrenOf:@"w"] isEqual:@[@"b"]]);
    assert([[f.mirror recordFor:@"b"][@"label"] isEqual:@"OK"]);
    assert([f.changes containsObject:@"a destroyed"] && [f.changes containsObject:@"c destroyed"]);   // the app's word
    NSUInteger focus = [f.client.sent indexOfObject:@{@"op": @"focus"}];
    [f.client answer:focus with:@{@"element": FocusEvent(@"b", @[@70, @70, @20, @20]), @"ancestors": @[]}];
    assert([f.mirror.focusedRef isEqual:@"b"]);
    printf("  ok test_reset_keeps_what_is_held_and_warms_again\n");
}

static void test_focus_outside_held_tree_refreshes_and_is_freed(void) {
    Fixture f = warmed();
    [f.mirror applyEvent:FocusEvent(@"pop", @[@30, @30, @10, @10])];
    assert([f.mirror.focusedRef isEqual:@"pop"]);
    assert([[f.mirror recordFor:@"pop"][@"label"] isEqual:@"Item"]);
    // Where it is: its ancestry names the window.
    assert(f.client.sent.count == 2);
    assert([f.client.last isEqual:@{@"op": @"focus"}]);
    [f.client answer:1 with:@{@"element": FocusEvent(@"pop", @[@30, @30, @10, @10]),
                              @"ancestors": @[@{@"ref": @"menu"}, @{@"ref": @"w"}]}];
    [f.mirror refreshFramesOfWindow:@"w"];
    assert([f.client.last[@"op"] isEqual:@"extents"]);
    assert([f.client.last[@"refs"] containsObject:@"pop"]);
    [f.client answer:2 with:@{@"extents": @{@"pop": @[@35, @30, @10, @10]}}];
    assert([[f.mirror recordFor:@"pop"][@"extents"] isEqual:(@[@35, @30, @10, @10])]);
    // Focus moves into the tree: the outsider goes.
    NSMutableDictionary *b = [[FocusEvent(@"b", @[@70, @70, @20, @20]) mutableCopy] autorelease];
    [f.mirror applyEvent:b];
    assert([f.mirror recordFor:@"pop"] == nil);
    assert([f.mirror recordFor:@"b"] != nil);   // a node in the tree stays when focus leaves it
    [f.mirror applyEvent:FocusEvent(@"pop2", @[@30, @30, @10, @10])];
    assert([f.mirror recordFor:@"b"] != nil);
    // And it goes with its window.
    NSUInteger asked = f.client.sent.count - 1;
    [f.client answer:asked with:@{@"element": FocusEvent(@"pop2", @[@30, @30, @10, @10]),
                                  @"ancestors": @[@{@"ref": @"w"}]}];
    [f.mirror applyEvent:@{@"event": @"window", @"ref": @"w", @"opened": @NO}];
    assert([f.mirror recordFor:@"pop2"] == nil);
    assert(f.mirror.focusedRef == nil);
    printf("  ok test_focus_outside_held_tree_refreshes_and_is_freed\n");
}

static void test_focus_through_an_outside_nodes_child_frees_both(void) {
    Fixture f = warmed();
    [f.mirror applyEvent:FocusEvent(@"pop", @[@30, @30, @10, @10])];   // never placed: no answer
    assert([[f.mirror childrenOf:@"pop"] count] == 0);
    assert([f.client.last isEqual:(@{@"op": @"subtree", @"ref": @"pop", @"limit": @200})]);
    [f.client answer:f.client.sent.count - 1 with:Subtree(@[
        Rec(@"pop", @"AXMenu", nil, @[@30, @30, @10, @10], @[@"item"], nil),
        Rec(@"item", @"AXMenuItem", @"Item", @[@30, @30, @10, @5], @[], @"pop")], NO)];
    [f.mirror applyEvent:FocusEvent(@"item", @[@30, @30, @10, @5])];
    assert([f.mirror recordFor:@"pop"] != nil);   // focus is still under it
    [f.mirror applyEvent:FocusEvent(@"b", @[@70, @70, @20, @20])];
    assert([f.mirror recordFor:@"item"] == nil);
    assert([f.mirror recordFor:@"pop"] == nil);
    assert([f.mirror childrenOf:@"pop"] == nil);
    printf("  ok test_focus_through_an_outside_nodes_child_frees_both\n");
}

static void test_null_root_confirm_ends_provisional(void) {
    Fixture f = provisional();
    NSString *ok = Saved(OKPath);
    [f.mirror applyEvent:@{@"event": @"confirm", @"window": @"w", @"path": @"frame", @"ref": [NSNull null], @"record": [NSNull null]}];
    assert(![f.mirror isProvisional:@"w"]);
    assert([f.mirror recordFor:ok] == nil);
    assert([f.changes containsObject:[ok stringByAppendingString:@" destroyed"]]);
    // Asked about now, the window fetches its live tree, and hears its changes.
    assert([f.mirror childrenOf:@"w"] == nil);
    assert([f.client.last isEqual:(@{@"op": @"subtree", @"ref": @"w", @"limit": @200})]);
    [f.client answer:f.client.sent.count - 1 with:Subtree(@[
        Rec(@"w", @"AXGroup", nil, @[@0, @0, @100, @100], @[], nil)], NO)];
    NSUInteger before = f.client.sent.count;
    [f.mirror applyEvent:@{@"event": @"children", @"ref": @"w"}];
    assert(f.client.sent.count == before + 1);
    printf("  ok test_null_root_confirm_ends_provisional\n");
}

// A window whose saved structure turned out gone, and whose warm-up failed too, holds no record of
// its own: a hit test there answers nothing yet, and fetches the window.
static void test_hit_on_a_window_without_its_record_fetches_it(void) {
    Fixture f = provisional();
    [f.mirror applyEvent:@{@"event": @"confirm", @"window": @"w", @"path": @"frame", @"ref": [NSNull null], @"record": [NSNull null]}];
    NSUInteger before = f.client.sent.count;
    assert([f.mirror hitRef:NSMakePoint(15, 15) inWindow:@"w"] == nil);
    assert(f.client.sent.count == before + 1);
    assert([f.client.last isEqual:(@{@"op": @"subtree", @"ref": @"w", @"limit": @200})]);
    [f.client answer:before with:Subtree(@[
        Rec(@"w", @"AXGroup", nil, @[@0, @0, @100, @100], @[@"b"], nil),
        Rec(@"b", @"AXButton", @"OK", @[@10, @10, @20, @20], @[], @"w")], NO)];
    assert([[f.mirror hitRef:NSMakePoint(15, 15) inWindow:@"w"] isEqual:@"b"]);
    printf("  ok test_hit_on_a_window_without_its_record_fetches_it\n");
}

static void test_warm_before_root_confirm_ends_provisional(void) {
    Fixture f = provisional();
    [f.mirror warmWindow:@"w"];
    [f.client answer:0 with:Subtree(@[
        Rec(@"w", @"AXGroup", @"Title", @[@0, @0, @100, @100], @[@"app/1"], nil),
        Rec(@"app/1", @"AXButton", @"OK", @[@10, @10, @20, @20], @[], @"w")], NO)];
    assert(![f.mirror isProvisional:@"w"]);
    assert([[f.mirror childrenOf:@"w"] isEqual:@[@"app/1"]]);
    NSUInteger before = f.client.sent.count;
    [f.mirror applyEvent:@{@"event": @"children", @"ref": @"w"}];
    assert(f.client.sent.count == before + 1);
    // The confirms still come; the saved node becomes the live one.
    [f.mirror applyEvent:@{@"event": @"confirm", @"window": @"w", @"path": OKPath, @"ref": @"app/1",
                           @"record": Rec(@"app/1", @"AXButton", @"OK", @[@10, @10, @20, @20], @[], @"w")}];
    assert([[f.mirror liveRefFor:Saved(OKPath)] isEqual:@"app/1"]);
    assert([[f.mirror childrenOf:@"w"] isEqual:@[@"app/1"]]);
    printf("  ok test_warm_before_root_confirm_ends_provisional\n");
}

// The warm-up lands before the confirms, as it does now that it is sent right behind provisional.
// Its lists hold only what is showing; a confirm lists every child, so it keeps the warm-up's list
// and only names the saved node by its live ref.
static void test_confirm_after_the_warm_up_keeps_its_showing_children(void) {
    Fixture f = provisional();
    [f.mirror warmWindow:@"w"];
    [f.client answer:0 with:Subtree(@[
        Rec(@"w", @"AXGroup", @"Title", @[@0, @0, @100, @100], @[@"app/1", @"app/9"], nil),
        Rec(@"app/1", @"AXButton", @"OK", @[@10, @10, @20, @20], @[@"app/5", @"app/6"], @"w"),
        Rec(@"app/5", @"AXImage", nil, @[@12, @12, @5, @5], @[], @"app/1")], NO)];
    assert([[f.mirror childrenOf:@"w"] isEqual:@[@"app/1"]]);
    assert([[f.mirror childrenOf:@"app/1"] isEqual:@[@"app/5"]]);
    [f.changes removeAllObjects];
    [f.mirror applyEvent:@{@"event": @"confirm", @"window": @"w", @"path": @"frame", @"ref": @"w",
                           @"record": Rec(@"w", @"AXGroup", @"Title", @[@0, @0, @100, @100], @[@"app/1", @"app/9"], nil)}];
    [f.mirror applyEvent:@{@"event": @"confirm", @"window": @"w", @"path": OKPath, @"ref": @"app/1",
                           @"record": Rec(@"app/1", @"AXButton", @"OK", @[@10, @10, @20, @20], @[@"app/5", @"app/6"], @"w")}];
    assert([[f.mirror liveRefFor:Saved(OKPath)] isEqual:@"app/1"]);
    assert([[f.mirror childrenOf:@"w"] isEqual:@[@"app/1"]]);
    assert([[f.mirror childrenOf:@"app/1"] isEqual:@[@"app/5"]]);
    for (NSString *change in f.changes) assert(![change hasSuffix:@" created"]);
    assert([f.mirror parentOf:@"app/9"] == nil && [f.mirror parentOf:@"app/6"] == nil);
    printf("  ok test_confirm_after_the_warm_up_keeps_its_showing_children\n");
}

static void test_late_confirm_after_window_closed_is_dropped(void) {
    Fixture f = provisional();
    NSString *ok = Saved(OKPath);
    [f.mirror applyEvent:@{@"event": @"confirm", @"window": @"w", @"path": @"frame", @"ref": @"w",
                           @"record": Rec(@"w", @"AXGroup", nil, @[@0, @0, @100, @100], @[@"app/1"], nil)}];
    [f.mirror applyEvent:@{@"event": @"window", @"ref": @"w", @"opened": @NO}];
    assert([f.mirror recordFor:ok] == nil);
    assert(![f.mirror isProvisional:ok]);
    [f.mirror applyEvent:@{@"event": @"confirm", @"window": @"w", @"path": OKPath, @"ref": @"app/1",
                           @"record": Rec(@"app/1", @"AXButton", @"OK", @[@10, @10, @20, @20], @[], @"w")}];
    assert([f.mirror recordFor:ok] == nil);
    assert([f.mirror recordFor:@"app/1"] == nil);
    assert([f.mirror childrenOf:@"w"] == nil);
    assert([[f.mirror liveRefFor:ok] isEqual:ok]);
    assert([f.changes containsObject:@"w destroyed"]);
    printf("  ok test_late_confirm_after_window_closed_is_dropped\n");
}

static void test_password_node_holds_length_only(void) {
    Fixture f = make();
    [f.mirror warmWindow:@"w"];
    NSMutableDictionary *secret = [[Rec(@"pw", @"AXTextField", @"Password", @[@10, @10, @50, @20], @[], @"w") mutableCopy] autorelease];
    secret[@"subrole"] = @"AXSecureTextField";
    secret[@"atspi_role"] = @"password text";
    secret[@"value"] = @"hunter2";
    secret[@"text"] = @"hunter2";
    secret[@"length"] = @7;
    [f.client answer:0 with:Subtree(@[
        Rec(@"w", @"AXGroup", nil, @[@0, @0, @100, @100], @[@"pw"], nil), secret], NO)];
    NSDictionary *held = [f.mirror recordFor:@"pw"];
    assert([held[@"length"] isEqual:@7]);
    assert(held[@"value"] == nil && held[@"text"] == nil);
    assert([held[@"label"] isEqual:@"Password"]);
    // Events about it, even one only its AT-SPI role gives away, hold no text either.
    NSMutableDictionary *typed = [[secret mutableCopy] autorelease];
    [typed removeObjectForKey:@"subrole"];
    typed[@"value"] = @"hunter22";
    typed[@"length"] = @8;
    for (NSString *kind in @[@"focus", @"text", @"caret", @"name"]) {
        NSMutableDictionary *event = [[typed mutableCopy] autorelease];
        event[@"event"] = kind;
        [f.mirror applyEvent:event];
        held = [f.mirror recordFor:@"pw"];
        assert([held[@"length"] isEqual:@8]);
        assert(held[@"value"] == nil && held[@"text"] == nil);
        assert([[held description] rangeOfString:@"hunter"].location == NSNotFound);
    }
    printf("  ok test_password_node_holds_length_only\n");
}

static void test_frames_refresh_in_one_extents_request(void) {
    Fixture f = warmed();
    [f.changes removeAllObjects];
    [f.mirror refreshFramesOfWindow:@"w"];
    assert(f.client.sent.count == 2);
    NSDictionary *asked = f.client.last;
    assert([asked[@"op"] isEqual:@"extents"]);
    assert([[NSSet setWithArray:asked[@"refs"]] isEqual:([NSSet setWithArray:@[@"w", @"a", @"b", @"c"]])]);
    [f.mirror refreshFramesOfWindow:@"w"];   // moved again before the answer: once more after it
    assert(f.client.sent.count == 2);
    [f.client answer:1 with:@{@"extents": @{@"w": @[@0, @0, @100, @100], @"a": @[@15, @10, @50, @50],
                                            @"b": [NSNull null], @"c": @[@25, @20, @10, @10]}}];
    assert([[f.mirror recordFor:@"a"][@"extents"] isEqual:(@[@15, @10, @50, @50])]);
    assert([[f.mirror recordFor:@"b"][@"extents"] isEqual:(@[@70, @70, @20, @20])]);
    assert([f.changes isEqual:@[@"w frame"]]);   // once for the window, however many moved
    assert(f.client.sent.count == 3);
    assert([f.client.last[@"op"] isEqual:@"extents"]);
    printf("  ok test_frames_refresh_in_one_extents_request\n");
}

static void test_events_update_records_and_report(void) {
    Fixture f = warmed();
    [f.changes removeAllObjects];
    NSMutableDictionary *b = [[Rec(@"b", @"AXButton", @"Cancel", @[@70, @70, @20, @20], @[], @"w") mutableCopy] autorelease];
    [b removeObjectForKey:@"children"]; [b removeObjectForKey:@"parent"];
    b[@"event"] = @"name";
    [f.mirror applyEvent:b];
    assert([[f.mirror recordFor:@"b"][@"label"] isEqual:@"Cancel"]);
    assert([f.changes containsObject:@"b title"]);
    b[@"event"] = @"focus";
    [f.mirror applyEvent:b];
    assert([f.mirror.focusedRef isEqual:@"b"]);
    assert([f.changes containsObject:@"b focus"]);
    [f.mirror applyEvent:@{@"event": @"state", @"ref": @"b", @"state": @"checked", @"on": @YES}];
    assert([[f.mirror recordFor:@"b"][@"states"] containsObject:@"checked"]);
    assert([f.changes containsObject:@"b state"]);
    // Showing changes refetch the parent; a closed window goes with all it held.
    NSUInteger before = f.client.sent.count;
    [f.mirror applyEvent:@{@"event": @"state", @"ref": @"c", @"state": @"showing", @"on": @NO}];
    assert(f.client.sent.count == before + 1);
    assert([f.client.last isEqual:(@{@"op": @"subtree", @"ref": @"a", @"limit": @200})]);
    [f.mirror applyEvent:@{@"event": @"window", @"ref": @"w", @"opened": @NO}];
    assert([f.mirror recordFor:@"w"] == nil && [f.mirror recordFor:@"c"] == nil);
    assert([f.changes containsObject:@"w destroyed"]);
    printf("  ok test_events_update_records_and_report\n");
}

static void test_forget_window_drops_everything(void) {
    Fixture f = warmed();
    [f.mirror refreshFramesOfWindow:@"w"];
    [f.mirror forgetWindow:@"w"];
    assert([f.mirror recordFor:@"w"] == nil && [f.mirror recordFor:@"c"] == nil);
    assert([f.mirror hitRef:NSMakePoint(25, 25) inWindow:@"w"] == nil);
    Fixture g = provisional();   // a saved node a live list replaced goes too
    [g.mirror applyEvent:@{@"event": @"confirm", @"window": @"w", @"path": @"frame", @"ref": @"w",
                           @"record": Rec(@"w", @"AXGroup", nil, @[@0, @0, @100, @100], @[@"app/1"], nil)}];
    [g.mirror forgetWindow:@"w"];
    assert(![g.mirror isProvisional:Saved(OKPath)]);
    assert([g.mirror recordFor:Saved(OKPath)] == nil);
    NSUInteger reported = f.changes.count;
    [f.client answer:1 with:@{@"extents": @{@"a": @[@1, @1, @1, @1]}}];
    assert([f.mirror recordFor:@"a"] == nil);
    assert(f.changes.count == reported);
    printf("  ok test_forget_window_drops_everything\n");
}

static void test_idle_mirror_sends_nothing(void) {
    Fixture f = warmed();
    NSUInteger before = f.client.sent.count;
    for (int i = 0; i <= 50; i++) {
        fakeNow += 0.1;
        [f.mirror tick];
    }
    assert(f.client.sent.count == before);
    printf("  ok test_idle_mirror_sends_nothing\n");
}

static void test_asking_refreshes_frames_about_once_a_second(void) {
    Fixture f = warmed();
    NSUInteger before = f.client.sent.count;
    [f.mirror hitRef:NSMakePoint(25, 25) inWindow:@"w"];
    fakeNow += 1.0;
    [f.mirror tick];
    assert(f.client.sent.count == before + 1);
    assert([f.client.last[@"op"] isEqual:@"extents"]);
    fakeNow += 1.5;   // no question since: quiet
    [f.mirror tick];
    assert(f.client.sent.count == before + 1);
    printf("  ok test_asking_refreshes_frames_about_once_a_second\n");
}

// What the elements need besides records: where a node sits, a record arriving for a node that was
// only listed (a reader saw it as an empty group), and a saved node confirmed under its live ref.
static void test_places_first_records_and_confirms_are_reported(void) {
    Fixture f = warmed();
    assert([[f.mirror parentOf:@"c"] isEqual:@"a"] && [f.mirror parentOf:@"w"] == nil);
    assert([[f.mirror windowOf:@"c"] isEqual:@"w"] && [f.mirror windowOf:@"nowhere"] == nil);
    assert(f.mirror.client == f.client);

    Fixture g = make();
    [g.mirror warmWindow:@"w"];
    [g.client answer:0 with:Subtree(@[Rec(@"w", @"AXGroup", nil, @[@0, @0, @100, @100], @[@"a", @"b"], nil),
                                      Rec(@"a", @"AXGroup", nil, @[@10, @10, @50, @50], @[], @"w")], YES)];
    [g.client answer:1 with:nil];
    assert([g.mirror recordFor:@"b"] == nil);
    [g.changes removeAllObjects];
    [g.client answer:2 with:@{@"element": Rec(@"b", @"AXButton", @"OK", @[@60, @60, @10, @10], @[], nil)}];
    assert([g.changes isEqual:@[@"b created"]]);

    Fixture h = provisional();
    NSString *ok = Saved(OKPath);
    [h.mirror applyEvent:@{@"event": @"confirm", @"window": @"w", @"path": OKPath, @"ref": @"app/1",
                           @"record": Rec(@"app/1", @"AXButton", @"OK", @[@10, @10, @20, @20], @[], @"w")}];
    assert([h.changes containsObject:[ok stringByAppendingString:@" confirmed"]]);
    assert([[h.mirror parentOf:@"app/1"] isEqual:@"w"] && [[h.mirror windowOf:ok] isEqual:@"w"]);
    printf("  ok test_places_first_records_and_confirms_are_reported\n");
}

// A node the warm-up was to go on under went meanwhile: it goes on under the next one.
static void test_warm_goes_on_past_a_node_gone_on_the_way(void) {
    Fixture f = make();
    [f.mirror warmWindow:@"w"];
    [f.client answer:0 with:Subtree(@[Rec(@"w", @"AXGroup", nil, @[@0, @0, @100, @100], @[@"a", @"b", @"c"], nil),
                                      Rec(@"a", @"AXGroup", nil, @[@10, @10, @50, @50], @[], @"w")], YES)];
    assert([f.client.last isEqual:(@{@"op": @"subtree", @"ref": @"b", @"limit": @1990})]);
    [f.client answer:1 with:@{@"gone": @YES}];
    assert(f.client.sent.count == 3);
    assert([f.client.last isEqual:(@{@"op": @"subtree", @"ref": @"c", @"limit": @1980})]);
    printf("  ok test_warm_goes_on_past_a_node_gone_on_the_way\n");
}

// The warm-up read the saved button's live node before its confirm came: the confirm changes
// nothing a reader sees, so nothing is reported changed.
static void test_confirm_after_the_live_record_reports_no_change(void) {
    Fixture f = provisional();
    [f.mirror warmWindow:@"w"];
    [f.client answer:0 with:Subtree(@[
        Rec(@"w", @"AXGroup", @"Title", @[@0, @0, @100, @100], @[@"app/1"], nil),
        Rec(@"app/1", @"AXButton", @"Sign In", @[@11, @10, @20, @20], @[], @"w")], NO)];
    [f.changes removeAllObjects];
    [f.mirror applyEvent:@{@"event": @"confirm", @"window": @"w", @"path": OKPath, @"ref": @"app/1",
                           @"record": Rec(@"app/1", @"AXButton", @"Sign In", @[@11, @10, @20, @20], @[], @"w")}];
    assert([[f.mirror liveRefFor:Saved(OKPath)] isEqual:@"app/1"]);
    for (NSString *change in f.changes)
        assert([change hasSuffix:@" confirmed"] || [change hasSuffix:@" children"]);
    printf("  ok test_confirm_after_the_live_record_reports_no_change\n");
}

// A window the warm-up found empty whose saved structure turned out gone: its list stands.
static void test_a_saved_window_gone_keeps_its_live_empty_list(void) {
    Fixture f = provisional();
    [f.mirror warmWindow:@"w"];
    [f.client answer:0 with:Subtree(@[Rec(@"w", @"AXGroup", @"Title", @[@0, @0, @100, @100], @[], nil)], NO)];
    [f.mirror applyEvent:@{@"event": @"confirm", @"window": @"w", @"path": @"frame", @"ref": [NSNull null], @"record": [NSNull null]}];
    NSUInteger before = f.client.sent.count;
    assert([[f.mirror childrenOf:@"w"] isEqual:@[]]);
    assert(f.client.sent.count == before);
    printf("  ok test_a_saved_window_gone_keeps_its_live_empty_list\n");
}

// Focus held off the tree goes when focus leaves it, and says so, so no element is left for it.
static void test_focus_leaving_an_outside_node_reports_it_destroyed(void) {
    Fixture f = warmed();
    [f.mirror applyEvent:FocusEvent(@"pop", @[@30, @30, @10, @10])];
    [f.mirror applyEvent:FocusEvent(@"b", @[@70, @70, @20, @20])];
    assert([f.mirror recordFor:@"pop"] == nil);
    assert([f.changes containsObject:@"pop destroyed"]);
    assert(![f.changes containsObject:@"b destroyed"]);
    printf("  ok test_focus_leaving_an_outside_node_reports_it_destroyed\n");
}

// A popup's window is also a node of the main window's tree: forgetting the popup takes it out of
// the main window's list, which is told, though the popup's own view hears nothing.
static void test_forgetting_a_popup_tells_the_window_whose_list_held_it(void) {
    Fixture f = warmed();
    [f.mirror warmWindow:@"a"];
    [f.client answer:f.client.sent.count - 1 with:Subtree(@[
        Rec(@"a", @"AXGroup", nil, @[@10, @10, @50, @50], @[@"c"], @"w"),
        Rec(@"c", @"AXButton", @"Go", @[@20, @20, @10, @10], @[], @"a")], NO)];
    [f.changes removeAllObjects];
    [f.mirror forgetWindow:@"a"];
    assert([f.changes containsObject:@"w children"]);
    assert(![f.changes containsObject:@"a destroyed"] && ![f.changes containsObject:@"c destroyed"]);
    printf("  ok test_forgetting_a_popup_tells_the_window_whose_list_held_it\n");
}

static NSDictionary *TextFocus(NSString *ref, id value, NSInteger caret) {
    NSMutableDictionary *e = [[FocusEvent(ref, @[@10, @10, @50, @10]) mutableCopy] autorelease];
    e[@"role"] = @"AXTextField";
    e[@"value"] = value;
    e[@"length"] = @5;
    e[@"caret"] = @(caret);
    return e;
}

static NSUInteger SentOp(Fixture f, NSString *op, NSUInteger from) {
    NSUInteger n = 0;
    for (NSUInteger i = from; i < f.client.sent.count; i++) if ([f.client.sent[i][@"op"] isEqual:op]) n++;
    return n;
}

// The focus event's record carries a field's text: it isn't asked for again.
static void test_focus_on_a_field_asks_its_text_only_when_the_record_lacks_it(void) {
    Fixture f = warmed();
    [f.mirror applyEvent:TextFocus(@"t", @"hello", 2)];
    assert(SentOp(f, @"text", 0) == 0);
    assert([[f.mirror textOf:@"t"] isEqual:@"hello"]);
    [f.mirror applyEvent:TextFocus(@"u", [NSNull null], 2)];
    assert(SentOp(f, @"text", 0) == 1);
    printf("  ok test_focus_on_a_field_asks_its_text_only_when_the_record_lacks_it\n");
}

// A field taken out of the copy while the boxes of its characters were on their way asks for them
// again when it is back, rather than waiting on replies that no longer count.
static void test_a_removed_fields_character_boxes_are_asked_again(void) {
    Fixture f = warmed();
    [f.mirror applyEvent:TextFocus(@"t", @"hello", 2)];
    assert(SentOp(f, @"range_extents", 0) == 2);
    [f.mirror applyEvent:FocusEvent(@"b", @[@70, @70, @20, @20])];   // focus leaves: it goes
    NSUInteger before = f.client.sent.count;
    [f.mirror applyEvent:TextFocus(@"t", @"hello", 2)];
    assert(SentOp(f, @"range_extents", before) == 2);
    printf("  ok test_a_removed_fields_character_boxes_are_asked_again\n");
}

// A window whose frames may have moved has them refreshed at the next question; it is warmed again
// only when a list fetched since came back cut short.
static void test_only_a_cut_short_list_warms_a_window_again(void) {
    Fixture f = warmed();
    fakeNow += 2;
    [f.mirror framesMayHaveMovedInWindow:@"w"];
    NSUInteger before = f.client.sent.count;
    [f.mirror warmWindowIfStale:@"w"];
    assert(f.client.sent.count == before);
    [f.mirror recordFor:@"a"];
    assert([f.client.last[@"op"] isEqual:@"extents"]);
    [f.client answer:f.client.sent.count - 1 with:nil];
    [f.mirror applyEvent:@{@"event": @"children", @"ref": @"a"}];
    [f.client answer:f.client.sent.count - 1 with:Subtree(@[
        Rec(@"a", @"AXGroup", nil, @[@10, @10, @50, @50], @[@"c", @"d"], @"w"),
        Rec(@"c", @"AXButton", @"Go", @[@20, @20, @10, @10], @[], @"a")], YES)];
    before = f.client.sent.count;
    [f.mirror warmWindowIfStale:@"w"];
    assert(f.client.sent.count == before + 1);
    assert([f.client.last isEqual:(@{@"op": @"subtree", @"ref": @"w", @"limit": @2000})]);
    printf("  ok test_only_a_cut_short_list_warms_a_window_again\n");
}

// A focused field the warm-up found hidden (listed, not showing) is in its window all the same:
// asking about it keeps its caret's characters fetched as the caret moves.
static void test_a_hidden_fields_questions_count_for_its_window(void) {
    Fixture f = make();
    [f.mirror warmWindow:@"w"];
    [f.client answer:0 with:Subtree(@[Rec(@"w", @"AXGroup", nil, @[@0, @0, @100, @100], @[@"a"], nil),
                                      Rec(@"a", @"AXGroup", nil, @[@10, @10, @50, @50], @[@"h"], @"w")], NO)];
    assert([[f.mirror windowOf:@"h"] isEqual:@"w"]);
    [f.mirror applyEvent:TextFocus(@"h", @"hello", 2)];
    [f.mirror textOf:@"h"];
    NSUInteger before = f.client.sent.count;
    [f.mirror applyEvent:@{@"event": @"caret", @"ref": @"h", @"role": @"AXTextField", @"value": @"hello",
                           @"length": @5, @"caret": @4, @"extents": @[@10, @10, @50, @10]}];
    assert(SentOp(f, @"range_extents", before) >= 1);
    printf("  ok test_a_hidden_fields_questions_count_for_its_window\n");
}

// After a reset, a node held before it that the new warm-up didn't bring back is asked about when
// a reader next asks for it: gone in the gap, it is reported destroyed.
static void test_a_node_gone_during_a_reset_is_reported_when_the_warm_up_says_so(void) {
    Fixture f = warmed();
    [f.mirror applyEvent:@{@"event": @"reset"}];
    // Until the app answers, what was held is what a reader is shown.
    assert([f.mirror recordFor:@"c"] != nil && [f.mirror recordFor:@"a"] != nil);
    NSUInteger warm = [f.client.sent indexOfObject:@{@"op": @"subtree", @"ref": @"w", @"limit": @2000}
                                           inRange:NSMakeRange(1, f.client.sent.count - 1)];
    [f.changes removeAllObjects];
    [f.client answer:warm with:Subtree(@[
        Rec(@"w", @"AXGroup", @"Title", @[@0, @0, @100, @100], @[@"b"], nil),
        Rec(@"b", @"AXButton", @"OK", @[@70, @70, @20, @20], @[], @"w")], NO)];
    assert([f.changes containsObject:@"c destroyed"] && [f.changes containsObject:@"a destroyed"]);
    NSUInteger before = f.client.sent.count;
    assert([f.mirror recordFor:@"b"] != nil);
    assert([f.mirror recordFor:@"c"] == nil && [f.mirror recordFor:@"a"] == nil);
    assert(f.client.sent.count == before);   // nothing asked of what went
    printf("  ok test_a_node_gone_during_a_reset_is_reported_when_the_warm_up_says_so\n");
}

// Brought back by the warm-up after a reset, a node is no longer in doubt: gone later, it is
// reported once, when it goes, and a reader asking after that is not answered by a second report.
static void test_a_node_brought_back_after_a_reset_is_no_longer_in_doubt(void) {
    Fixture f = warmed();
    [f.mirror applyEvent:@{@"event": @"reset"}];
    NSUInteger warm = [f.client.sent indexOfObject:@{@"op": @"subtree", @"ref": @"w", @"limit": @2000}
                                           inRange:NSMakeRange(1, f.client.sent.count - 1)];
    [f.client answer:warm with:Subtree(@[
        Rec(@"w", @"AXGroup", @"Title", @[@0, @0, @100, @100], @[@"a", @"b"], nil),
        Rec(@"a", @"AXGroup", nil, @[@10, @10, @50, @50], @[@"c"], @"w"),
        Rec(@"b", @"AXButton", @"OK", @[@70, @70, @20, @20], @[], @"w"),
        Rec(@"c", @"AXButton", @"Go", @[@20, @20, @10, @10], @[], @"a")], NO)];
    [f.mirror applyEvent:@{@"event": @"children", @"ref": @"a"}];
    [f.client answer:f.client.sent.count - 1 with:Subtree(@[
        Rec(@"a", @"AXGroup", nil, @[@10, @10, @50, @50], @[], @"w")], NO)];
    assert([f.changes containsObject:@"c destroyed"]);
    [f.changes removeAllObjects];
    NSUInteger before = f.client.sent.count;
    assert([f.mirror recordFor:@"c"] == nil);   // a stale reader
    assert(f.client.sent.count == before);
    assert(![f.changes containsObject:@"c destroyed"]);
    printf("  ok test_a_node_brought_back_after_a_reset_is_no_longer_in_doubt\n");
}

// A window let go of after a reset takes its nodes still in doubt with it.
static void test_a_window_let_go_takes_its_nodes_in_doubt(void) {
    Fixture f = warmed();
    [f.mirror applyEvent:@{@"event": @"reset"}];
    [f.mirror forgetWindow:@"w"];
    NSUInteger before = f.client.sent.count;
    assert([f.mirror recordFor:@"c"] == nil);
    assert(f.client.sent.count == before);
    printf("  ok test_a_window_let_go_takes_its_nodes_in_doubt\n");
}

// Each step of a warm-up costs, whatever its reply holds: a list of thousands of rows that aren't
// showing, each answering with nothing, doesn't turn into thousands of requests.
static void test_a_warm_up_under_many_empty_lists_stays_within_its_budget(void) {
    Fixture f = make();
    [f.mirror warmWindow:@"w"];
    NSMutableArray *rows = [NSMutableArray array];
    for (int i = 0; i < 3000; i++) [rows addObject:[NSString stringWithFormat:@"r%d", i]];
    [f.client answer:0 with:Subtree(@[Rec(@"w", @"AXGroup", nil, @[@0, @0, @100, @100], rows, nil)], YES)];
    NSUInteger answered = 1;
    while (answered < f.client.sent.count && answered < 5000) {
        [f.client answer:answered++ with:Subtree(@[], NO)];   // not showing: nothing below it
    }
    assert(f.client.sent.count <= 1 + 2000 / 10);
    printf("  ok test_a_warm_up_under_many_empty_lists_stays_within_its_budget\n");
}

// A window of 5,000 held nodes shaped like a web page: 50 full-window wrappers, one in another,
// then boxes four to a box, each a quarter of the one holding it; and a few that sit outside the
// box holding them. The bench in review5 put a hit at 37 ms here, as every hit walked every node.
static Fixture fiveThousand(void) {
    Fixture f = make();
    [f.mirror warmWindow:@"w"];
    NSMutableArray *records = [NSMutableArray array];
    [records addObject:Rec(@"w", @"AXGroup", nil, @[@0, @0, @1024, @1024], @[@"c0"], nil)];
    for (int i = 0; i < 50; i++) {
        NSString *ref = [NSString stringWithFormat:@"c%d", i], *up = i ? [NSString stringWithFormat:@"c%d", i - 1] : @"w";
        NSArray *kids = @[i < 49 ? [NSString stringWithFormat:@"c%d", i + 1] : @"q"];
        [records addObject:Rec(ref, @"AXGroup", nil, @[@0, @0, @1024, @1024], kids, up)];
    }
    // Breadth first, four to a box, until 5,000 in all.
    NSMutableArray *queue = [NSMutableArray arrayWithObject:@[@"q", @"c49", @0, @0, @1024]];
    NSUInteger made = records.count;
    NSMutableArray *boxes = [NSMutableArray array];
    while (queue.count) {
        NSArray *box = queue[0];
        [queue removeObjectAtIndex:0];
        made++;
        double x = [box[2] doubleValue], y = [box[3] doubleValue], size = [box[4] doubleValue];
        NSMutableArray *kids = [NSMutableArray array];
        for (int k = 0; k < 4 && made + queue.count < 5000 && size >= 2; k++) {
            NSString *kid = [NSString stringWithFormat:@"%@%d", box[0], k];
            [kids addObject:kid];
            [queue addObject:@[kid, box[0], @(x + (k % 2) * size / 2), @(y + (k / 2) * size / 2), @(size / 2)]];
        }
        [boxes addObject:@[box, kids]];
    }
    for (NSArray *pair in boxes) {
        NSArray *box = pair[0];
        [records addObject:Rec(box[0], @"AXGroup", nil, @[box[2], box[3], box[4], box[4]], pair[1], box[1])];
    }
    // Twenty boxes sit outside the box holding them (an absolutely placed badge, a menu).
    for (int i = 0; i < 20; i++) {
        NSMutableDictionary *r = [[records[records.count - 1 - i * 7] mutableCopy] autorelease];
        r[@"extents"] = @[@(2000 + i), @(2000), @4, @4];
        records[records.count - 1 - i * 7] = r;
    }
    assert(records.count == 5000);
    [f.client answer:0 with:Subtree(records, NO)];
    return f;
}

// Review5 I1: a hit looks at the nodes whose boxes hold the point and their siblings, and at those
// placed outside what holds them, not at every node held.
static void test_a_hit_among_five_thousand_nodes_looks_at_few(void) {
    Fixture f = fiveThousand();
    double start = cpuNow();
    (void)[f.mirror hitRefs:NSMakePoint(1, 1) inWindow:@"w"];   // what a hit keeps between changes
    double first = cpuNow() - start;
    NSUInteger most = 0;
    start = cpuNow();
    for (int i = 0; i < 200; i++) {
        NSPoint at = NSMakePoint((i * 37) % 1024 + 0.5, (i * 91) % 1024 + 0.5);
        NSArray *refs = [f.mirror hitRefs:at inWindow:@"w"];
        assert(refs.count >= 51);   // the wrappers and the boxes down to the smallest
        most = MAX(most, f.mirror.hitVisits);
    }
    double each = (cpuNow() - start) / 200;
    fprintf(stderr, "  a hit among 5,000 nodes: %lu nodes looked at, %.3f ms of CPU (the first after a change: %.1f ms)\n",
            (unsigned long)most, each * 1000, first * 1000);
    assert(most <= 200);
    assert(each < 0.002);
    printf("  ok test_a_hit_among_five_thousand_nodes_looks_at_few\n");
}

// The same point asked again, with nothing changed, is the answer kept; a box moved, it is not.
static void test_a_hit_asked_again_is_kept_until_something_moves(void) {
    Fixture f = warmed();
    assert([[f.mirror hitRef:NSMakePoint(25, 25) inWindow:@"w"] isEqual:@"c"]);
    assert([[f.mirror hitRef:NSMakePoint(25, 25) inWindow:@"w"] isEqual:@"c"]);
    assert(f.mirror.hitVisits == 0);
    [f.mirror refreshFramesOfWindow:@"w"];
    [f.client answer:f.client.sent.count - 1 with:@{@"extents": @{@"c": @[@40, @40, @10, @10]}}];
    assert([[f.mirror hitRef:NSMakePoint(25, 25) inWindow:@"w"] isEqual:@"a"]);
    assert([[f.mirror hitRef:NSMakePoint(45, 45) inWindow:@"w"] isEqual:@"c"]);
    [f.mirror applyEvent:@{@"event": @"state", @"ref": @"c", @"state": @"showing", @"on": @NO}];
    [f.client answer:f.client.sent.count - 1 with:Subtree(@[
        Rec(@"a", @"AXGroup", nil, @[@10, @10, @50, @50], @[], @"w")], NO)];
    assert([[f.mirror hitRef:NSMakePoint(45, 45) inWindow:@"w"] isEqual:@"a"]);
    printf("  ok test_a_hit_asked_again_is_kept_until_something_moves\n");
}

// Review5 M1: a node outside the box holding it ranks over the nodes holding the point above it
// (it is drawn over them), and under the rest: a page's document never hides what it wraps, and a
// row scrolled out of its list never covers the toolbar's button.
static void test_a_node_outside_its_box_ranks_over_its_ancestors_only(void) {
    Fixture f = make();
    [f.mirror warmWindow:@"w"];
    [f.client answer:0 with:Subtree(@[
        Rec(@"w", @"AXGroup", nil, @[@0, @0, @100, @100], @[@"doc"], nil),
        Rec(@"doc", @"AXGroup", nil, @[@0, @0, @100, @100], @[@"main"], @"w"),
        Rec(@"main", @"AXGroup", nil, @[@0, @0, @100, @100], @[@"list", @"bar", @"wrap"], @"doc"),
        Rec(@"list", @"AXList", nil, @[@0, @20, @100, @50], @[@"row"], @"main"),
        Rec(@"row", @"AXGroup", nil, @[@0, @10, @100, @20], @[@"text"], @"list"),
        Rec(@"text", @"AXStaticText", nil, @[@0, @10, @100, @20], @[], @"row"),
        Rec(@"bar", @"AXGroup", nil, @[@0, @0, @100, @20], @[@"button"], @"main"),
        Rec(@"button", @"AXButton", @"Back", @[@0, @0, @50, @20], @[], @"bar"),
        Rec(@"wrap", @"AXGroup", nil, @[@0, @0, @0, @0], @[@"badge"], @"main"),
        Rec(@"badge", @"AXButton", @"3", @[@80, @80, @10, @10], @[@"dot"], @"wrap"),
        Rec(@"dot", @"AXImage", nil, @[@82, @82, @4, @4], @[], @"badge")], NO)];
    // On the toolbar, where the row scrolled out of its list overlaps it: the button first.
    assert([[f.mirror hitRefs:NSMakePoint(10, 15) inWindow:@"w"]
            isEqual:(@[@"button", @"bar", @"text", @"row", @"main", @"doc"])]);
    // On the badge, outside the empty box that wraps it: the badge over the page, not under it.
    assert([[f.mirror hitRefs:NSMakePoint(83, 83) inWindow:@"w"] isEqual:(@[@"dot", @"badge", @"main", @"doc"])]);
    printf("  ok test_a_node_outside_its_box_ranks_over_its_ancestors_only\n");
}

// Review5 M1: the app's own answer for a point forgets a node the copy lets go of, and a point
// asked while another was on its way is asked once that answer lands.
static void test_the_apps_hit_answer_forgets_what_goes_and_asks_the_latest_point(void) {
    Fixture f = warmed();
    assert([f.mirror appHitAt:NSMakePoint(25, 25) xid:7 inWindow:@"w"] == nil);
    NSUInteger asked = f.client.sent.count - 1;
    assert([f.client.sent[asked] isEqual:(@{@"op": @"hit", @"xid": @7, @"x": @25, @"y": @25})]);
    assert([f.mirror appHitAt:NSMakePoint(80, 80) xid:7 inWindow:@"w"] == nil);   // one at a time
    assert(f.client.sent.count == asked + 1);
    [f.client answer:asked with:@{@"element": @{@"ref": @"c"}, @"ancestors": @[]}];
    assert(f.client.sent.count == asked + 2);   // the point the reader is at now
    assert([f.client.last isEqual:(@{@"op": @"hit", @"xid": @7, @"x": @80, @"y": @80})]);
    [f.client answer:asked + 1 with:@{@"element": @{@"ref": @"b"}, @"ancestors": @[]}];
    assert(f.client.sent.count == asked + 2);
    assert([[f.mirror appHitAt:NSMakePoint(80, 80) xid:7 inWindow:@"w"] isEqual:@"b"]);
    // b goes from the copy: its answer isn't given for it any more, and the point is asked again.
    [f.mirror applyEvent:@{@"event": @"children", @"ref": @"w"}];
    [f.client answer:f.client.sent.count - 1 with:Subtree(@[
        Rec(@"w", @"AXGroup", @"Title", @[@0, @0, @100, @100], @[@"a"], nil),
        Rec(@"a", @"AXGroup", nil, @[@10, @10, @50, @50], @[@"c"], @"w"),
        Rec(@"c", @"AXButton", @"Go", @[@20, @20, @10, @10], @[], @"a")], NO)];
    assert([f.mirror recordFor:@"b"] == nil);
    NSUInteger before = f.client.sent.count;
    assert([f.mirror appHitAt:NSMakePoint(80, 80) xid:7 inWindow:@"w"] == nil);
    assert(f.client.sent.count == before + 1 && [f.client.last[@"op"] isEqual:@"hit"]);
    printf("  ok test_the_apps_hit_answer_forgets_what_goes_and_asks_the_latest_point\n");
}

// The refs a request names (an extents' list, or one ref).
static NSArray *RefsOf(NSDictionary *request) {
    return request[@"refs"] ?: (request[@"ref"] ? @[request[@"ref"]] : @[]);
}

// Each frame refresh a reader keeps asking for: a second on, the extents request sent, and its
// reply from `answer` (the refs asked -> the reply).
static NSArray *Refresh(Fixture f, NSDictionary *(^answer)(NSArray *refs)) {
    [f.mirror hitRef:NSMakePoint(1, 1) inWindow:@"w"];   // a reader is asking about the window
    fakeNow += 1.1;
    NSUInteger before = f.client.sent.count;
    [f.mirror tick];
    if (f.client.sent.count == before) return @[];
    NSDictionary *asked = f.client.last;
    assert([asked[@"op"] isEqual:@"extents"]);
    [f.client answer:f.client.sent.count - 1 with:answer(asked[@"refs"])];
    return asked[@"refs"];
}

static NSDictionary *Boxes(NSArray *refs, NSSet *gone, NSSet *late) {
    NSMutableDictionary *extents = [NSMutableDictionary dictionary];
    NSMutableArray *g = [NSMutableArray array], *l = [NSMutableArray array];
    for (NSString *ref in refs) {
        if ([gone containsObject:ref]) [g addObject:ref];
        else if ([late containsObject:ref]) [l addObject:ref];
        else extents[ref] = @[@0, @0, @100, @100];
    }
    return @{@"extents": extents, @"gone": g, @"late": l};
}

// K1: a node gone from the app (AT-SPI said UnknownObject) stayed held, and every refresh asked it
// again: one ref 49 times in 150 s in the sixth run, and Zoom's Qt logged 20,283 lookups of paths it
// no longer had before it crashed. Gone, it goes as a destroyed node does, and is never asked again.
static void test_a_node_that_answers_gone_goes_and_is_never_asked_again(void) {
    Fixture f = warmed();
    [f.changes removeAllObjects];
    NSUInteger before = f.client.sent.count;
    NSArray *asked = Refresh(f, ^NSDictionary *(NSArray *refs) { return Boxes(refs, [NSSet setWithObject:@"c"], nil); });
    assert([asked containsObject:@"c"]);
    assert([f.changes containsObject:@"c destroyed"]);
    assert([f.changes containsObject:@"a children"]);
    assert([[f.mirror heldChildrenOf:@"a"] isEqual:@[]]);
    assert([f.mirror heldRecordFor:@"c"] == nil);
    for (int tick = 0; tick < 10; tick++)
        Refresh(f, ^NSDictionary *(NSArray *refs) { return Boxes(refs, [NSSet setWithObject:@"c"], nil); });
    assert([f.mirror recordFor:@"c"] == nil);
    assert([f.mirror childrenOf:@"c"] == nil);
    // A list that still names it, the app's own late: never held, never asked.
    [f.mirror applyEvent:@{@"event": @"children", @"ref": @"a"}];
    [f.client answer:f.client.sent.count - 1 with:Subtree(@[
        Rec(@"a", @"AXGroup", nil, @[@10, @10, @50, @50], @[@"c"], @"w")], YES)];
    assert([[f.mirror heldChildrenOf:@"a"] isEqual:@[]]);
    for (NSUInteger i = before + 1; i < f.client.sent.count; i++)
        assert(![RefsOf(f.client.sent[i]) containsObject:@"c"]);
    // After a reset (the service dialed again) it is anyone's again.
    [f.mirror applyEvent:@{@"event": @"reset"}];
    NSUInteger warm = f.client.sent.count - 2;   // the warm-up, then the focus
    assert([f.client.sent[warm][@"op"] isEqual:@"subtree"]);
    [f.client answer:warm with:Subtree(@[
        Rec(@"w", @"AXGroup", @"Title", @[@0, @0, @100, @100], @[@"a"], nil),
        Rec(@"a", @"AXGroup", nil, @[@10, @10, @50, @50], @[@"c"], @"w")], YES)];
    assert([f.client.last isEqual:(@{@"op": @"subtree", @"ref": @"c", @"limit": @1990})]);
    printf("  ok test_a_node_that_answers_gone_goes_and_is_never_asked_again\n");
}

// G2: a frame the app didn't answer for in time leaves the frame held as it was; the node stays,
// and is asked at the next refresh as ever: nothing is passed over, nothing frozen.
static void test_a_late_frame_leaves_the_old_frame_and_is_asked_next_time(void) {
    Fixture f = warmed();
    NSSet *late = [NSSet setWithObject:@"c"];
    NSMutableString *pattern = [NSMutableString string];   // per refresh: c asked (x) or not (.)
    NSDictionary *(^stillLate)(NSArray *) = ^NSDictionary *(NSArray *refs) { return Boxes(refs, nil, late); };
    for (int tick = 0; tick < 6; tick++)
        [pattern appendString:[Refresh(f, stillLate) containsObject:@"c"] ? @"x" : @"."];
    assert([pattern isEqualToString:@"xxxxxx"]);
    assert([[f.mirror heldRecordFor:@"c"][@"extents"] isEqual:(@[@20, @20, @10, @10])]);
    assert([[f.mirror heldChildrenOf:@"a"] isEqual:@[@"c"]]);
    // A question answered late as a whole is no answer: nothing is dropped for it.
    [f.mirror applyEvent:@{@"event": @"children", @"ref": @"a"}];
    [f.client answer:f.client.sent.count - 1 with:@{@"late": @YES}];
    assert([[f.mirror heldChildrenOf:@"a"] isEqual:@[@"c"]]);
    printf("  ok test_a_late_frame_leaves_the_old_frame_and_is_asked_next_time\n");
}

// A chat switch: a hundred nodes of the old conversation go at once. They cost a hundred questions
// that answer gone in all, not a hundred a refresh.
static void test_a_hundred_gone_at_once_cost_a_hundred_questions_in_all(void) {
    Fixture f = make();
    [f.mirror warmWindow:@"w"];
    NSMutableArray *kids = [NSMutableArray array], *records = [NSMutableArray array];
    for (int i = 0; i < 100; i++) [kids addObject:[NSString stringWithFormat:@"m%d", i]];
    [records addObject:Rec(@"w", @"AXGroup", nil, @[@0, @0, @100, @100], [kids arrayByAddingObject:@"b"], nil)];
    for (NSString *kid in kids) [records addObject:Rec(kid, @"AXStaticText", nil, @[@0, @0, @10, @10], @[], @"w")];
    [records addObject:Rec(@"b", @"AXButton", @"OK", @[@70, @70, @20, @20], @[], @"w")];
    [f.client answer:0 with:Subtree(records, NO)];
    NSSet *gone = [NSSet setWithArray:kids];
    __block NSUInteger failed = 0;
    for (int tick = 0; tick < 10; tick++)
        Refresh(f, ^NSDictionary *(NSArray *refs) {
            for (NSString *ref in refs) if ([gone containsObject:ref]) failed++;
            return Boxes(refs, gone, nil);
        });
    assert(failed == 100);
    assert([[f.mirror heldChildrenOf:@"w"] isEqual:@[@"b"]]);
    printf("  ok test_a_hundred_gone_at_once_cost_a_hundred_questions_in_all\n");
}


// The index of the last request for `op` (and `ref`, where given), or NSNotFound.
static NSUInteger LastSent(Fixture f, NSString *op, NSString *ref) {
    for (NSUInteger i = f.client.sent.count; i-- > 0;)
        if ([f.client.sent[i][@"op"] isEqual:op] && (!ref || [f.client.sent[i][@"ref"] isEqual:ref])) return i;
    return NSNotFound;
}

// W holding M (the main area) holding P1 (a conversation pane) holding m1 and m2; and B.
static Fixture conversation(void) {
    Fixture f = make();
    [f.mirror warmWindow:@"w"];
    [f.client answer:0 with:Subtree(@[
        Rec(@"w", @"AXGroup", @"Title", @[@0, @0, @100, @100], @[@"main", @"b"], nil),
        Rec(@"main", @"AXGroup", nil, @[@30, @0, @70, @100], @[@"p1"], @"w"),
        Rec(@"b", @"AXButton", @"OK", @[@0, @0, @20, @20], @[], @"w"),
        Rec(@"p1", @"AXGroup", @"Alice", @[@30, @0, @70, @100], @[@"m1", @"m2"], @"main"),
        Rec(@"m1", @"AXStaticText", @"hi", @[@30, @0, @70, @10], @[], @"p1"),
        Rec(@"m2", @"AXStaticText", @"yo", @[@30, @10, @70, @10], @[], @"p1")], NO)];
    return f;
}

// The seventh run's blocker: on a chat switch the pane's list fetch came back late, and the pane
// was out of the tree for good. Under slow replies (late, or no reply at all), nothing held is
// lost, and the next children event asks again and brings the pane back.
static void test_a_chat_switch_under_slow_replies_brings_the_pane_on_the_next_children_event(void) {
    Fixture f = conversation();
    [f.changes removeAllObjects];
    [f.mirror applyEvent:@{@"event": @"children", @"ref": @"main"}];   // Bob's chat replaces Alice's
    NSUInteger asked = LastSent(f, @"subtree", @"main");
    assert(asked != NSNotFound);
    [f.client answer:asked with:@{@"late": @YES}];
    // Nothing held is lost because the reply was late.
    assert([[f.mirror heldChildrenOf:@"main"] isEqual:@[@"p1"]]);
    assert([[f.mirror heldChildrenOf:@"p1"] isEqual:(@[@"m1", @"m2"])] && [f.mirror heldRecordFor:@"m1"] != nil);
    assert(f.changes.count == 0);
    // The old conversation goes, as the app says.
    Refresh(f, ^NSDictionary *(NSArray *refs) { return Boxes(refs, [NSSet setWithArray:@[@"p1", @"m1", @"m2"]], nil); });
    assert([[f.mirror heldChildrenOf:@"main"] isEqual:@[]]);
    // The app's next children event: asked again, and answered.
    [f.mirror applyEvent:@{@"event": @"children", @"ref": @"main"}];
    NSUInteger again = LastSent(f, @"subtree", @"main");
    assert(again != NSNotFound && again > asked);
    [f.client answer:again with:Subtree(@[
        Rec(@"main", @"AXGroup", nil, @[@30, @0, @70, @100], @[@"p2"], @"w"),
        Rec(@"p2", @"AXGroup", @"Bob", @[@30, @0, @70, @100], @[@"n1"], @"main"),
        Rec(@"n1", @"AXStaticText", @"hey", @[@30, @0, @70, @10], @[], @"p2")], NO)];
    assert([[f.mirror heldChildrenOf:@"main"] isEqual:@[@"p2"]]);
    assert([[f.mirror heldChildrenOf:@"p2"] isEqual:@[@"n1"]]);
    assert([[f.mirror heldRecordFor:@"n1"][@"label"] isEqual:@"hey"]);
    printf("  ok test_a_chat_switch_under_slow_replies_brings_the_pane_on_the_next_children_event\n");
}

static NSUInteger SentSince(Fixture f, NSString *op, NSString *ref, NSUInteger from) {
    NSUInteger n = 0;
    for (NSUInteger i = from; i < f.client.sent.count; i++)
        if ([f.client.sent[i][@"op"] isEqual:op] && [f.client.sent[i][@"ref"] isEqual:ref]) n++;
    return n;
}

// Review10 I3 (its probe P1): run 7's blocker by a reader's door. A held list whose refetch was
// late, or got no reply, was asked again only by the app's next children event, so the pane stayed
// out of the tree until the next chat switch. Now the next reader question, hit or frame refresh
// that touches it asks again, once each time it is late.
static void test_a_held_list_whose_refetch_was_late_is_asked_again_by_a_reader(void) {
    // A reader's question.
    Fixture f = conversation();
    [f.mirror applyEvent:@{@"event": @"children", @"ref": @"main"}];
    [f.client answer:LastSent(f, @"subtree", @"main") with:@{@"late": @YES}];
    NSUInteger from = f.client.sent.count;
    assert([[f.mirror childrenOf:@"main"] isEqual:@[@"p1"]]);   // what it held, meanwhile
    [f.mirror childrenOf:@"main"];
    assert(SentSince(f, @"subtree", @"main", from) == 1);       // once, while that one is on its way
    [f.client answer:LastSent(f, @"subtree", @"main") with:nil];
    from = f.client.sent.count;
    [f.mirror childrenOf:@"main"];
    assert(SentSince(f, @"subtree", @"main", from) == 1);       // no reply: asked again
    [f.client answer:LastSent(f, @"subtree", @"main") with:Subtree(@[
        Rec(@"main", @"AXGroup", nil, @[@30, @0, @70, @100], @[@"p2"], @"w"),
        Rec(@"p2", @"AXGroup", @"Bob", @[@30, @0, @70, @100], @[], @"main")], NO)];
    assert([[f.mirror heldChildrenOf:@"main"] isEqual:@[@"p2"]]);
    from = f.client.sent.count;
    [f.mirror childrenOf:@"main"];
    assert(SentSince(f, @"subtree", @"main", from) == 0);       // answered: held, not asked

    // A hit inside it.
    Fixture g = conversation();
    [g.mirror applyEvent:@{@"event": @"children", @"ref": @"main"}];
    [g.client answer:LastSent(g, @"subtree", @"main") with:nil];
    from = g.client.sent.count;
    [g.mirror hitRef:NSMakePoint(60, 50) inWindow:@"w"];
    assert(SentSince(g, @"subtree", @"main", from) == 1);

    // The probe: the old pane buried by a refresh, then nothing from the app.
    Fixture h = conversation();
    [h.mirror applyEvent:@{@"event": @"children", @"ref": @"main"}];
    [h.client answer:LastSent(h, @"subtree", @"main") with:@{@"late": @YES}];
    from = h.client.sent.count;
    Refresh(h, ^NSDictionary *(NSArray *refs) { return Boxes(refs, [NSSet setWithArray:@[@"p1", @"m1", @"m2"]], nil); });
    assert([[h.mirror heldChildrenOf:@"main"] isEqual:@[]]);
    assert(SentSince(h, @"subtree", @"main", from) == 1);       // the refresh touched it
    [h.client answer:LastSent(h, @"subtree", @"main") with:Subtree(@[
        Rec(@"main", @"AXGroup", nil, @[@30, @0, @70, @100], @[@"p2"], @"w"),
        Rec(@"p2", @"AXGroup", @"Bob", @[@30, @0, @70, @100], @[], @"main")], NO)];
    assert([[h.mirror heldChildrenOf:@"main"] isEqual:@[@"p2"]]);
    printf("  ok test_a_held_list_whose_refetch_was_late_is_asked_again_by_a_reader\n");
}

// Review9 C1: a list fetch that got no reply (the client's nil: its own timeout, an error, no
// socket) or a late one left the list wedged, every later children event on it swallowed. Nothing
// is ever frozen: each children event after one asks again.
static void test_a_list_fetch_without_a_reply_leaves_later_children_events_working(void) {
    Fixture f = conversation();
    NSArray *replies = @[[NSNull null], @{@"late": @YES}, @{@"records": @[], @"truncated": @YES}, [NSNull null]];
    NSUInteger last = NSNotFound;
    for (id reply in replies) {
        [f.mirror applyEvent:@{@"event": @"children", @"ref": @"p1"}];
        NSUInteger asked = LastSent(f, @"subtree", @"p1");
        assert(asked != NSNotFound && asked != last);
        last = asked;
        [f.client answer:asked with:reply == [NSNull null] ? nil : reply];
        assert([[f.mirror heldChildrenOf:@"p1"] isEqual:(@[@"m1", @"m2"])]);
    }
    [f.mirror applyEvent:@{@"event": @"children", @"ref": @"p1"}];
    NSUInteger asked = LastSent(f, @"subtree", @"p1");
    assert(asked != last);
    [f.client answer:asked with:Subtree(@[
        Rec(@"p1", @"AXGroup", @"Alice", @[@30, @0, @70, @100], @[@"m3"], @"main"),
        Rec(@"m3", @"AXStaticText", @"new", @[@30, @0, @70, @10], @[], @"p1")], NO)];
    assert([[f.mirror heldChildrenOf:@"p1"] isEqual:@[@"m3"]]);
    printf("  ok test_a_list_fetch_without_a_reply_leaves_later_children_events_working\n");
}

// Review9 I3: VoiceOver asked for a list the warm-up was waiting on, and the warm-up stopped there:
// the rest of its queue was never fetched. A reader's question never stalls a warm-up, and one
// step answered late leaves its node for a question to ask, and goes on under the next.
static void test_a_reader_asking_for_a_list_the_warm_up_is_fetching_never_stalls_it(void) {
    Fixture f = make();
    [f.mirror warmWindow:@"w"];
    [f.client answer:0 with:Subtree(@[
        Rec(@"w", @"AXGroup", nil, @[@0, @0, @100, @100], @[@"t", @"pane", @"nav"], nil)], YES)];
    NSUInteger table = LastSent(f, @"subtree", @"t");
    assert(table == 1);
    assert([f.mirror childrenOf:@"t"] == nil);   // VoiceOver reaches the table: already on its way
    assert(f.client.sent.count == 2);
    [f.client answer:table with:@{@"late": @YES}];
    assert(LastSent(f, @"subtree", @"pane") != NSNotFound);   // the warm-up goes on
    assert([f.mirror childrenOf:@"t"] == nil);   // the table is asked again, for the reader
    NSUInteger reader = LastSent(f, @"subtree", @"t");
    assert(reader > table);
    [f.client answer:reader with:Subtree(@[Rec(@"t", @"AXTable", nil, @[@0, @0, @50, @100], @[], @"w")], NO)];
    [f.client answer:LastSent(f, @"subtree", @"pane") with:Subtree(@[
        Rec(@"pane", @"AXGroup", nil, @[@50, @0, @50, @100], @[], @"w")], NO)];
    assert(LastSent(f, @"subtree", @"nav") != NSNotFound);
    printf("  ok test_a_reader_asking_for_a_list_the_warm_up_is_fetching_never_stalls_it\n");
}

// Review9 I2: after a reconnect, lists the warm-up's first reply didn't reach kept what they held
// before it for good. Each held list is asked again from the app (by the warm-up, or a reader's
// question first), so what was added in the gap appears and what died goes.
static void test_after_a_reconnect_a_held_list_is_refreshed_from_the_app(void) {
    Fixture f = make();
    [f.mirror warmWindow:@"w"];
    [f.client answer:0 with:Subtree(@[
        Rec(@"w", @"AXGroup", nil, @[@0, @0, @100, @100], @[@"t", @"u"], nil),
        Rec(@"t", @"AXTable", nil, @[@0, @0, @50, @100], @[@"r1", @"r2"], @"w"),
        Rec(@"u", @"AXList", nil, @[@50, @0, @50, @100], @[@"i1"], @"w"),
        Rec(@"r1", @"AXRow", @"Alice", @[@0, @0, @50, @10], @[], @"t"),
        Rec(@"r2", @"AXRow", @"Bob", @[@0, @10, @50, @10], @[], @"t"),
        Rec(@"i1", @"AXStaticText", @"one", @[@50, @0, @50, @10], @[], @"u")], NO)];
    [f.mirror applyEvent:@{@"event": @"reset"}];
    // A reader asks for a list before the warm-up gets to it: what it holds, and asked.
    NSUInteger before = f.client.sent.count;
    assert([[f.mirror childrenOf:@"u"] isEqual:@[@"i1"]]);
    assert(f.client.sent.count == before + 1 && [f.client.last isEqual:(@{@"op": @"subtree", @"ref": @"u", @"limit": @200})]);
    NSUInteger list = f.client.sent.count - 1;
    [f.client answer:list with:Subtree(@[
        Rec(@"u", @"AXList", nil, @[@50, @0, @50, @100], @[@"i1", @"i2"], @"w"),
        Rec(@"i1", @"AXStaticText", @"one", @[@50, @0, @50, @10], @[], @"u"),
        Rec(@"i2", @"AXStaticText", @"two", @[@50, @10, @50, @10], @[], @"u")], NO)];
    assert([[f.mirror heldChildrenOf:@"u"] isEqual:(@[@"i1", @"i2"])]);
    before = f.client.sent.count;
    [f.mirror childrenOf:@"u"];   // refreshed: not asked again
    assert(f.client.sent.count == before);
    // The warm-up's first reply is cut short above the table: the table is asked, not passed over.
    NSUInteger warm = LastSent(f, @"subtree", @"w");
    [f.changes removeAllObjects];
    [f.client answer:warm with:Subtree(@[
        Rec(@"w", @"AXGroup", nil, @[@0, @0, @100, @100], @[@"t", @"u"], nil)], YES)];
    assert([[f.mirror heldChildrenOf:@"t"] isEqual:(@[@"r1", @"r2"])]);   // held meanwhile
    NSUInteger table = LastSent(f, @"subtree", @"t");
    assert(table != NSNotFound && table > warm);
    [f.client answer:table with:Subtree(@[
        Rec(@"t", @"AXTable", nil, @[@0, @0, @50, @100], @[@"r3", @"r1"], @"w"),
        Rec(@"r3", @"AXRow", @"Carol", @[@0, @0, @50, @10], @[], @"t"),
        Rec(@"r1", @"AXRow", @"Alice", @[@0, @10, @50, @10], @[], @"t")], NO)];
    assert([[f.mirror heldChildrenOf:@"t"] isEqual:(@[@"r3", @"r1"])]);
    assert([f.changes containsObject:@"r3 created"] && [f.changes containsObject:@"r2 destroyed"]);
    assert(LastSent(f, @"subtree", @"u") == list);   // refreshed already: the warm-up passes it over
    printf("  ok test_after_a_reconnect_a_held_list_is_refreshed_from_the_app\n");
}

// N2: in the seventh run every frame refresh asked every held, showing node. A refresh asks only
// frames that matter (those a reader is shown, and those holding one), 300 at most, round robin.
// Review9 I4: a silent group with children not held, or listed without records, matters too: a
// hit has to descend into it to ask for what is below it.
static void test_frame_refreshes_ask_what_is_shown_300_at_a_time_round_robin(void) {
    Fixture f = make();
    [f.mirror warmWindow:@"w"];
    NSMutableArray *rows = [NSMutableArray array], *records = [NSMutableArray array];
    for (int i = 0; i < 1000; i++) [rows addObject:[NSString stringWithFormat:@"r%d", i]];
    [records addObject:Rec(@"w", @"AXGroup", nil, @[@0, @0, @100, @100], @[@"t", @"blank", @"wrap", @"unwalked", @"bare"], nil)];
    NSMutableDictionary *table = [[Rec(@"t", @"AXTable", nil, @[@0, @0, @100, @100], rows, @"w") mutableCopy] autorelease];
    table[@"atspi_role"] = @"table";
    [records addObject:table];
    for (NSString *row in rows) [records addObject:Rec(row, @"AXStaticText", row, @[@0, @0, @10, @1], @[], @"t")];
    [records addObject:Rec(@"blank", @"AXGroup", nil, @[@0, @0, @5, @5], @[], @"w")];   // says nothing, holds nothing
    [records addObject:Rec(@"wrap", @"AXGroup", nil, @[@0, @0, @5, @5], @[@"go"], @"w")];   // holds a button
    [records addObject:Rec(@"go", @"AXButton", @"Go", @[@0, @0, @5, @5], @[], @"wrap")];
    [records addObject:Rec(@"unwalked", @"AXGroup", nil, @[@5, @5, @5, @5], @[@"deep"], @"w")];   // its child not reached
    [f.client answer:0 with:Subtree(records, YES)];
    // A silent group whose children were never held: a record of it alone.
    NSMutableDictionary *bare = [[Rec(@"bare", @"AXGroup", nil, @[@10, @10, @5, @5], @[], @"w") mutableCopy] autorelease];
    [bare removeObjectForKey:@"children"]; [bare removeObjectForKey:@"parent"];
    bare[@"event"] = @"name";
    [f.mirror applyEvent:bare];
    assert([f.mirror heldRecordFor:@"bare"] != nil && [f.mirror heldChildrenOf:@"bare"] == nil);
    NSMutableArray *seen = [NSMutableArray array];
    for (int tick = 0; tick < 6; tick++) {
        NSArray *asked = Refresh(f, ^NSDictionary *(NSArray *refs) { return Boxes(refs, nil, nil); });
        assert(asked.count <= 300);
        [seen addObjectsFromArray:asked];
    }
    NSSet *all = [NSSet setWithArray:seen];
    assert([all containsObject:@"w"] && [all containsObject:@"wrap"] && [all containsObject:@"go"]);
    assert([all containsObject:@"unwalked"] && [all containsObject:@"bare"]);
    assert(![all containsObject:@"blank"]);
    for (NSString *row in rows) assert([all containsObject:row]);
    // Round robin: each asked once before any is asked again.
    NSUInteger first = [seen indexOfObject:@"r0"];
    NSUInteger again = [seen indexOfObject:@"r0" inRange:NSMakeRange(first + 1, seen.count - first - 1)];
    assert(again != NSNotFound);
    NSSet *between = [NSSet setWithArray:[seen subarrayWithRange:NSMakeRange(first, again - first)]];
    assert([between isEqualToSet:all] && again - first == all.count);
    printf("  ok test_frame_refreshes_ask_what_is_shown_300_at_a_time_round_robin\n");
}

// A Signal-shaped app: a nav column of deep content, the chat table (a row group of 18 rows, each a
// cell holding a button) and a conversation of deep content.
static NSMutableDictionary *SignalApp(void) {
    NSMutableDictionary *app = [NSMutableDictionary dictionary];
    void (^add)(NSString *, NSString *, NSString *, NSArray *) = ^(NSString *ref, NSString *role, NSString *atspi, NSArray *kids) {
        app[ref] = @{@"role": role, @"atspi": atspi, @"kids": kids};
    };
    NSMutableArray *rows = [NSMutableArray array];
    for (int i = 0; i < 18; i++) {
        NSString *row = [NSString stringWithFormat:@"row%d", i], *cell = [row stringByAppendingString:@".cell"];
        NSString *button = [row stringByAppendingString:@".button"];
        [rows addObject:row];
        add(row, @"AXRow", @"table row", @[cell]);
        add(cell, @"AXCell", @"table cell", @[button]);
        add(button, @"AXButton", @"push button", @[]);
    }
    add(@"w", @"AXGroup", @"frame", @[@"nav", @"main", @"pane"]);
    add(@"main", @"AXGroup", @"section", @[@"table"]);
    add(@"table", @"AXTable", @"table", @[@"rowgroup"]);
    add(@"rowgroup", @"AXRow", @"table row", rows);
    // Deep content: four to a box, 300 boxes in each.
    for (NSString *top in @[@"nav", @"pane"]) {
        NSMutableArray *queue = [NSMutableArray arrayWithObject:top];
        int made = 1;
        while (queue.count) {
            NSString *at = queue[0];
            [queue removeObjectAtIndex:0];
            NSMutableArray *kids = [NSMutableArray array];
            for (int k = 0; k < 4 && made < 300; k++, made++) {
                NSString *kid = [NSString stringWithFormat:@"%@.%d", at, k];
                [kids addObject:kid];
                [queue addObject:kid];
            }
            add(at, kids.count ? @"AXGroup" : @"AXStaticText", kids.count ? @"section" : @"static", kids);
        }
    }
    return app;
}

// Answers the next request as a slow app does: a list fetch breadth first, at most `perReply`
// records, cut short (truncated) past them, as the service's deadline cuts a walk; each answer
// takes 50 ms. Anything else is late.
static void ServeSlowly(Fixture f, NSDictionary *app, NSUInteger *answered, NSInteger perReply) {
    if (*answered < f.client.sent.count) {
        NSDictionary *request = f.client.sent[*answered];
        NSUInteger i = (*answered)++;
        fakeNow += 0.05;
        NSString *ref = request[@"ref"];
        if (![request[@"op"] isEqual:@"subtree"]) { [f.client answer:i with:@{@"late": @YES}]; return; }
        if (!app[ref]) { [f.client answer:i with:@{@"gone": @YES}]; return; }
        NSMutableArray *records = [NSMutableArray array], *queue = [NSMutableArray arrayWithObject:@[ref, [NSNull null]]];
        NSInteger limit = MIN([request[@"limit"] integerValue], perReply);
        BOOL cut = NO;
        while (queue.count) {
            if ((NSInteger)records.count == limit) { cut = YES; break; }
            NSArray *at = queue[0];
            [queue removeObjectAtIndex:0];
            NSDictionary *node = app[at[0]];
            NSMutableDictionary *r = [[Rec(at[0], node[@"role"], at[0], @[@0, @0, @10, @10], node[@"kids"], at[1] == [NSNull null] ? nil : at[1]) mutableCopy] autorelease];
            r[@"atspi_role"] = node[@"atspi"];
            [records addObject:r];
            for (NSString *kid in node[@"kids"]) [queue addObject:@[kid, at[0]]];
        }
        [f.client answer:i with:Subtree(records, cut)];
    }
}

// N3: in the seventh run the chat table read "row 1 of 1" for about 80 s after launch: what the
// warm-up did fetch was deep content first. Against a slow app it goes on under what each reply
// cut short, lists and their rows before deep content: all 18 rows within 10 s.
static BOOL EveryRowHeld(Fixture f) {
    for (int i = 0; i < 18; i++)
        if (![f.mirror heldRecordFor:[NSString stringWithFormat:@"row%d", i]]) return NO;
    return [f.mirror heldChildrenOf:@"rowgroup"].count == 18;
}

static void test_a_warm_up_against_a_slow_app_holds_every_row_within_ten_seconds(void) {
    Fixture f = make();
    NSDictionary *app = SignalApp();
    NSUInteger answered = 0;
    [f.mirror warmWindow:@"w"];
    double start = fakeNow;
    while (fakeNow < start + 10 && answered < f.client.sent.count && !EveryRowHeld(f))
        ServeSlowly(f, app, &answered, 20);
    assert(EveryRowHeld(f));
    fprintf(stderr, "  18 rows held %.2f s after the warm-up began\n", fakeNow - start);
    printf("  ok test_a_warm_up_against_a_slow_app_holds_every_row_within_ten_seconds\n");
}

// N3: after a reconnect the chat list was out of the Mac tree for four minutes. A reconnect keeps
// what was held until the app's answers replace it: a warm-up late, or cut short, drops no list.
static void test_a_reconnect_never_drops_a_held_list(void) {
    Fixture f = make();
    NSDictionary *app = SignalApp();
    NSUInteger answered = 0;
    [f.mirror warmWindow:@"w"];
    while (answered < f.client.sent.count && !EveryRowHeld(f)) ServeSlowly(f, app, &answered, 1000);
    assert([f.mirror heldChildrenOf:@"rowgroup"].count == 18);
    answered = f.client.sent.count;   // nothing more answered from here but what the test says
    [f.changes removeAllObjects];
    [f.mirror applyEvent:@{@"event": @"reset"}];
    assert([f.mirror heldChildrenOf:@"rowgroup"].count == 18);
    NSUInteger warm = LastSent(f, @"subtree", @"w");
    assert(warm != NSNotFound);
    [f.client answer:warm with:@{@"late": @YES}];
    assert([f.mirror heldChildrenOf:@"rowgroup"].count == 18);
    [f.mirror warmWindow:@"w"];
    warm = LastSent(f, @"subtree", @"w");
    [f.client answer:warm with:Subtree(@[], YES)];
    assert([f.mirror heldChildrenOf:@"rowgroup"].count == 18);
    assert([[f.mirror heldChildrenOf:@"table"] isEqual:@[@"rowgroup"]]);
    assert(![f.changes containsObject:@"rowgroup destroyed"] && ![f.changes containsObject:@"table children"]);
    printf("  ok test_a_reconnect_never_drops_a_held_list\n");
}

int main(void) {
    @autoreleasepool {
        test_warm_window_fills_records();
        test_warm_continues_under_a_partial_reply();
        test_warm_window_once_at_a_time();
        test_miss_returns_nil_and_queues_one_fetch();
        test_reply_for_removed_node_is_dropped();
        test_gone_reply_removes_the_node();
        test_children_event_refetches_parent();
        test_hit_picks_deepest_showing();
        test_hit_queues_fetch_below_unheld();
        test_provisional_confirm_swaps_ref();
        test_a_node_confirmed_elsewhere_leaves_its_saved_parent();
    test_provisional_gone_removes_and_reports_destroyed();
        test_provisional_ignored_once_live();
        test_two_windows_with_the_same_saved_paths_stay_apart();
        test_reset_keeps_what_is_held_and_warms_again();
        test_focus_outside_held_tree_refreshes_and_is_freed();
        test_focus_through_an_outside_nodes_child_frees_both();
        test_null_root_confirm_ends_provisional();
        test_hit_on_a_window_without_its_record_fetches_it();
        test_warm_before_root_confirm_ends_provisional();
        test_confirm_after_the_warm_up_keeps_its_showing_children();
        test_late_confirm_after_window_closed_is_dropped();
        test_password_node_holds_length_only();
        test_frames_refresh_in_one_extents_request();
        test_events_update_records_and_report();
        test_forget_window_drops_everything();
        test_idle_mirror_sends_nothing();
        test_asking_refreshes_frames_about_once_a_second();
        test_places_first_records_and_confirms_are_reported();
        test_warm_goes_on_past_a_node_gone_on_the_way();
        test_confirm_after_the_live_record_reports_no_change();
        test_a_saved_window_gone_keeps_its_live_empty_list();
        test_focus_leaving_an_outside_node_reports_it_destroyed();
        test_forgetting_a_popup_tells_the_window_whose_list_held_it();
        test_focus_on_a_field_asks_its_text_only_when_the_record_lacks_it();
        test_a_removed_fields_character_boxes_are_asked_again();
        test_only_a_cut_short_list_warms_a_window_again();
        test_a_hidden_fields_questions_count_for_its_window();
        test_a_node_gone_during_a_reset_is_reported_when_the_warm_up_says_so();
        test_a_node_brought_back_after_a_reset_is_no_longer_in_doubt();
        test_a_window_let_go_takes_its_nodes_in_doubt();
        test_a_warm_up_under_many_empty_lists_stays_within_its_budget();
        test_a_hit_among_five_thousand_nodes_looks_at_few();
        test_a_hit_asked_again_is_kept_until_something_moves();
        test_a_node_outside_its_box_ranks_over_its_ancestors_only();
        test_the_apps_hit_answer_forgets_what_goes_and_asks_the_latest_point();
        test_a_node_that_answers_gone_goes_and_is_never_asked_again();
        test_a_late_frame_leaves_the_old_frame_and_is_asked_next_time();
        test_a_hundred_gone_at_once_cost_a_hundred_questions_in_all();
        test_a_chat_switch_under_slow_replies_brings_the_pane_on_the_next_children_event();
        test_a_held_list_whose_refetch_was_late_is_asked_again_by_a_reader();
        test_a_list_fetch_without_a_reply_leaves_later_children_events_working();
        test_a_reader_asking_for_a_list_the_warm_up_is_fetching_never_stalls_it();
        test_after_a_reconnect_a_held_list_is_refreshed_from_the_app();
        test_frame_refreshes_ask_what_is_shown_300_at_a_time_round_robin();
        test_a_warm_up_against_a_slow_app_holds_every_row_within_ten_seconds();
        test_a_reconnect_never_drops_a_held_list();
    }
    printf("test_accessibility_mirror: OK\n");
    return 0;
}
