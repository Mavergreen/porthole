// What a check reads from a Porthole window's accessibility group, and how the window keeps a
// looking check from acting: the inside snapshot (string-free, in Task 1's schema), the service's
// snapshot relayed, the check mode and the question log. A real window, a real mirror, a fake client.
#import <Cocoa/Cocoa.h>
#import "PortholeWindow.h"
#import "PortholeAccessibilityElement.h"
#import "PortholeAccessibilityMirror.h"
#import "PortholeAccessibilitySnapshot.h"
#include <assert.h>
#include <stdio.h>

// Records every request; answers them only in -serve.
@interface FakeClient : NSObject <PortholeAccessibilitySending>
@property(readonly) NSMutableArray *sent;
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
- (void)dealloc { [_sent release]; [_replies release]; [super dealloc]; }
- (void)send:(NSDictionary *)body reply:(void (^)(NSDictionary *))reply {
    [_sent addObject:body];
    [_replies addObject:reply ? (id)[[reply copy] autorelease] : (id)[NSNull null]];
}
- (void)serveWith:(NSDictionary *(^)(NSDictionary *))answer {
    while (_next < _sent.count) {
        NSUInteger i = _next++;
        id block = _replies[i];
        if (block != [NSNull null]) ((void (^)(NSDictionary *))block)(answer(_sent[i]));
    }
}
@end

static const long Xid = 0x2a00007;
static NSString *const W = @":1.2/w";
static NSMutableDictionary *app;   // ref -> record, with its children's refs
static NSTimeInterval fakeNow;
static NSDictionary *linuxSnapshot;

static NSString *R(NSString *name) { return [@":1.2/" stringByAppendingString:name]; }

static NSMutableDictionary *node(NSString *name, NSString *role, NSString *label, NSArray *children) {
    NSMutableArray *kids = [NSMutableArray array];
    for (NSString *k in children) [kids addObject:R(k)];
    return [NSMutableDictionary dictionaryWithDictionary:@{
        @"ref": R(name), @"role": role, @"subrole": [NSNull null], @"label": label ?: (id)[NSNull null],
        @"description": @"", @"value": [NSNull null], @"extents": @[@10, @20, @100, @30],
        @"states": @[@"enabled", @"showing"], @"actions": @[], @"length": [NSNull null], @"caret": [NSNull null],
        @"selection": [NSNull null], @"children": kids}];
}

static NSMutableDictionary *text(NSString *name, NSString *value) {
    NSMutableDictionary *r = node(name, @"AXTextField", @"Email", @[]);
    [r addEntriesFromDictionary:@{@"value": value, @"length": @(value.length), @"caret": @2,
                                  @"states": @[@"editable", @"enabled", @"focusable", @"showing"]}];
    return r;
}

static void buildApp(NSArray *top, NSArray *records) {
    [app release];
    app = [[NSMutableDictionary alloc] init];
    NSMutableDictionary *w = node(@"w", @"AXGroup", @"Sign In", top);
    w[@"extents"] = @[@0, @0, @800, @600];
    app[W] = w;
    for (NSDictionary *r in records) app[r[@"ref"]] = r;
}

// The service, answering from `app`.
static NSDictionary *serve(NSDictionary *r) {
    NSString *op = r[@"op"], *ref = r[@"ref"];
    if ([op isEqual:@"window"]) return [r[@"xid"] isEqual:@(Xid)] ? @{@"ref": W, @"element": app[W]} : @{@"ref": [NSNull null]};
    if ([op isEqual:@"provisional"]) return @{@"records": @[]};
    if ([op isEqual:@"element"]) return app[ref] ? @{@"element": app[ref]} : @{@"gone": @YES};
    if ([op isEqual:@"snapshot"]) return linuxSnapshot;
    if ([op isEqual:@"subtree"]) {
        NSMutableArray *records = [NSMutableArray array], *queue = [NSMutableArray arrayWithObject:ref];
        NSMutableDictionary *parents = [NSMutableDictionary dictionary];
        while (queue.count) {
            NSString *at = queue[0];
            [queue removeObjectAtIndex:0];
            NSMutableDictionary *record = [[app[at] mutableCopy] autorelease];
            if (!record) continue;
            record[@"parent"] = parents[at] ?: [NSNull null];
            [records addObject:record];
            for (NSString *kid in record[@"children"]) { parents[kid] = at; [queue addObject:kid]; }
        }
        return @{@"records": records, @"truncated": @NO};
    }
    if ([op isEqual:@"extents"]) {
        NSMutableDictionary *extents = [NSMutableDictionary dictionary];
        for (NSString *at in r[@"refs"]) extents[at] = app[at][@"extents"] ?: [NSNull null];
        return @{@"extents": extents};
    }
    if ([op isEqual:@"text"]) return @{@"text": app[ref][@"value"]};
    return @{@"ok": @YES};
}

typedef struct { FakeClient *client; PortholeAccessibilityMirror *mirror; PortholeWindow *window; NSView *view; } Fixture;

static void ignorePost(id element, NSString *notification) { (void)element; (void)notification; }

// A window found, warmed and answered.
static Fixture served(void) {
    Fixture f;
    f.client = [[[FakeClient alloc] init] autorelease];
    f.mirror = [[[PortholeAccessibilityMirror alloc] initWithClient:f.client] autorelease];
    f.window = [[[PortholeWindow alloc] initWithSession:NULL wid:3 frame:NSMakeRect(0, 0, 800, 600) overrideRedirect:NO
                                          parentTopLeft:NSZeroPoint title:@"Sign In" xid:Xid] autorelease];
    __block PortholeWindow *window = f.window;
    f.mirror.changed = ^(NSString *ref, NSString *what) { [window accessibilityChanged:ref what:what claim:NO]; };
    fakeNow = 1000;
    f.mirror.clock = ^NSTimeInterval { return fakeNow; };
    PortholeAccessibilityPostNotification = ignorePost;
    f.window.accessibilityMirror = f.mirror;
    f.view = f.window.nativeWindow.contentView;
    [f.client serveWith:^NSDictionary *(NSDictionary *r) { return serve(r); }];
    // Read the whole tree once, so that everything below is held.
    for (int i = 0; i < 3; i++) {
        (void)[f.view accessibilityAttributeValue:@"PortholeInsideSnapshot"];
        [f.client serveWith:^NSDictionary *(NSDictionary *r) { return serve(r); }];
    }
    return f;
}

static id child(Fixture f, NSUInteger i) {
    return [f.view accessibilityAttributeValue:NSAccessibilityChildrenAttribute][i];
}

static id jsonOf(id string) {
    assert([string isKindOfClass:[NSString class]]);
    id parsed = [NSJSONSerialization JSONObjectWithData:[string dataUsingEncoding:NSUTF8StringEncoding] options:0 error:NULL];
    assert(parsed);
    return parsed;
}

static NSUInteger SentSince(Fixture f, NSString *op, NSUInteger from) {
    NSUInteger n = 0;
    for (NSUInteger i = from; i < f.client.sent.count; i++) if ([f.client.sent[i][@"op"] isEqual:op]) n++;
    return n;
}

// Every word Task 1's vocabulary allows (base/porthole_a11y_vocabulary.json, from the source tree).
static NSSet *vocabulary(void) {
    NSData *data = [NSData dataWithContentsOfFile:@PORTHOLE_A11Y_VOCABULARY];
    assert(data);
    NSDictionary *lists = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
    NSMutableSet *words = [NSMutableSet set];
    for (NSString *key in lists) [words addObjectsFromArray:lists[key]];
    return words;
}

// Every string in a snapshot is a vocabulary word, a ref, or a path; every key the schema's.
static void assertStringFree(NSDictionary *n, NSSet *words) {
    NSSet *keys = [NSSet setWithArray:@[@"ref", @"path", @"role", @"subrole", @"named", @"states", @"actions",
                                         @"frame", @"attrs", @"text", @"children"]];
    assert([[NSSet setWithArray:n.allKeys] isEqual:keys]);
    NSRegularExpression *ref = [NSRegularExpression regularExpressionWithPattern:@"^:[0-9]+\\.[0-9]+(/[A-Za-z0-9_]+)+$" options:0 error:NULL];
    NSRegularExpression *path = [NSRegularExpression regularExpressionWithPattern:@"^([0-9]+(/[0-9]+)*)?$" options:0 error:NULL];
    assert(n[@"ref"] == [NSNull null] || [ref numberOfMatchesInString:n[@"ref"] options:0 range:NSMakeRange(0, [n[@"ref"] length])] == 1);
    assert([path numberOfMatchesInString:n[@"path"] options:0 range:NSMakeRange(0, [n[@"path"] length])] == 1);
    assert([words containsObject:n[@"role"]]);
    assert(n[@"subrole"] == [NSNull null] || [words containsObject:n[@"subrole"]]);
    assert(n[@"named"] == (id)kCFBooleanTrue || n[@"named"] == (id)kCFBooleanFalse);
    for (NSString *k in @[@"states", @"actions", @"attrs"])
        for (id s in n[k]) assert([s isKindOfClass:[NSString class]] && [words containsObject:s]);
    if (n[@"text"] != [NSNull null]) {
        NSDictionary *t = n[@"text"];
        assert([[NSSet setWithArray:t.allKeys] isEqual:([NSSet setWithArray:@[@"length", @"selection", @"lines"]])]);
        assert([t[@"length"] isKindOfClass:[NSNumber class]]);
    }
    assert(n[@"frame"] == [NSNull null] || [n[@"frame"] count] == 4);
    for (NSDictionary *c in n[@"children"]) assertStringFree(c, words);
}

static NSDictionary *find(NSDictionary *n, NSString *ref) {
    if ([n[@"ref"] isEqual:ref]) return n;
    for (NSDictionary *c in n[@"children"]) { NSDictionary *at = find(c, ref); if (at) return at; }
    return nil;
}

static void buildForm(void) {
    NSMutableDictionary *send = node(@"send", @"AXButton", @"Send", @[]);
    send[@"actions"] = @[@"click"];
    NSMutableDictionary *list = node(@"list", @"AXList", @"Contacts", @[@"r0", @"r1", @"r2"]);
    NSMutableDictionary *pw = text(@"pw", @"");
    [pw removeObjectForKey:@"value"];
    pw[@"label"] = @"Password";
    pw[@"subrole"] = @"AXSecureTextField";
    pw[@"length"] = @6;
    buildApp(@[@"send", @"list", @"pw"],
             @[send, list, node(@"r0", @"AXRow", @"Alice", @[]), node(@"r1", @"AXRow", @"Bob", @[]),
               node(@"r2", @"AXRow", @"Carol", @[]), pw]);
}

static void test_the_inside_snapshot_of_a_mirrored_window_is_string_free_and_shaped(void) {
    buildForm();
    Fixture f = served();
    NSString *json = [f.view accessibilityAttributeValue:@"PortholeInsideSnapshot"];
    NSDictionary *root = jsonOf(json);
    assertStringFree(root, vocabulary());
    for (NSString *content in @[@"Send", @"Contacts", @"Alice", @"Bob", @"Carol", @"Password", @"Sign In", @"Email"])
        assert([json rangeOfString:content].location == NSNotFound);
    assert([root[@"path"] isEqual:@""] && [root[@"ref"] isEqual:W] && [root[@"role"] isEqual:@"AXGroup"]);
    assert([root[@"states"] containsObject:@"enabled"]);   // a group, never read as dimmed
    assert([root[@"children"] count] == 3);

    NSDictionary *send = find(root, R(@"send"));
    assert([send[@"role"] isEqual:@"AXButton"] && [send[@"named"] boolValue] && [send[@"path"] isEqual:@"0"]);
    assert([send[@"actions"] isEqual:@[@"AXPress"]]);
    assert([send[@"states"] containsObject:@"enabled"]);
    assert([send[@"attrs"] containsObject:@"AXTitle"] && ![send[@"attrs"] containsObject:@"PortholeRef"]);
    assert([send[@"frame"] count] == 4 && [send[@"text"] isEqual:[NSNull null]]);

    NSDictionary *list = find(root, R(@"list"));
    assert([list[@"role"] isEqual:@"AXList"] && [list[@"path"] isEqual:@"1"]);
    NSUInteger rows = 0;
    for (NSDictionary *c in list[@"children"]) if ([c[@"role"] isEqual:@"AXRow"]) rows++;
    assert(rows == 3);
    assert([[list[@"children"][2] objectForKey:@"path"] isEqual:@"1/2"]);

    NSDictionary *pw = find(root, R(@"pw"));
    assert([pw[@"role"] isEqual:@"AXTextField"] && [pw[@"subrole"] isEqual:@"AXSecureTextField"] && [pw[@"named"] boolValue]);
    assert([pw[@"text"] isEqual:(@{@"length": @6, @"selection": [NSNull null], @"lines": [NSNull null]})]);
    assert([pw[@"states"] containsObject:@"editable"] && [pw[@"states"] containsObject:@"focusable"]);

    // Every element tells its ref.
    assert([[child(f, 0) accessibilityAttributeNames] containsObject:@"PortholeRef"]);
    assert([[child(f, 0) accessibilityAttributeValue:@"PortholeRef"] isEqual:R(@"send")]);
    printf("  ok test_the_inside_snapshot_of_a_mirrored_window_is_string_free_and_shaped\n");
}

// An action name, a role and a subrole outside the vocabulary are "other" (ruling R6).
@interface OddElement : NSObject
@end
@implementation OddElement
- (NSArray *)accessibilityAttributeNames { return @[NSAccessibilityRoleAttribute, NSAccessibilitySubroleAttribute, @"AXOddThing"]; }
- (id)accessibilityAttributeValue:(NSString *)a {
    if ([a isEqual:NSAccessibilityRoleAttribute]) return @"AXHologram";
    if ([a isEqual:NSAccessibilitySubroleAttribute]) return @"Send to Alice";
    return nil;
}
- (NSArray *)accessibilityActionNames { return @[NSAccessibilityPressAction, @"Drücken"]; }
- (BOOL)accessibilityIsAttributeSettable:(NSString *)a { (void)a; return NO; }
@end

static void test_names_outside_the_vocabulary_are_other(void) {
    OddElement *odd = [[[OddElement alloc] init] autorelease];
    NSDictionary *n = PortholeAccessibilityInsideSnapshot(odd);
    assert([n[@"role"] isEqual:@"other"] && [n[@"subrole"] isEqual:@"other"]);
    assert([n[@"actions"] isEqual:(@[@"AXPress", @"other"])]);
    assert([n[@"attrs"] isEqual:(@[@"AXRole", @"AXSubrole"])]);
    assert([n[@"ref"] isEqual:[NSNull null]] && [n[@"path"] isEqual:@""]);
    assertStringFree(n, vocabulary());
    printf("  ok test_names_outside_the_vocabulary_are_other\n");
}

static void buildActs(void) {
    NSMutableDictionary *send = node(@"send", @"AXButton", @"Send", @[]);
    send[@"actions"] = @[@"click"];
    send[@"states"] = @[@"enabled", @"focusable", @"showing"];
    buildApp(@[@"send", @"t"], @[send, text(@"t", @"hello")]);
}

// Press, set a value, set a selection, set focus; and focus the window's group.
static void actOn(Fixture f) {
    id send = child(f, 0), field = child(f, 1);
    [f.view accessibilitySetValue:@YES forAttribute:NSAccessibilityFocusedAttribute];
    [send accessibilityPerformAction:NSAccessibilityPressAction];
    [field accessibilitySetValue:@"typed" forAttribute:NSAccessibilityValueAttribute];
    [field accessibilitySetValue:[NSValue valueWithRange:NSMakeRange(1, 2)] forAttribute:NSAccessibilitySelectedTextRangeAttribute];
    [field accessibilitySetValue:@YES forAttribute:NSAccessibilityFocusedAttribute];
}

static void test_observe_refuses_every_act_and_counts_it(void) {
    buildActs();
    Fixture f = served();
    assert([[f.view accessibilityAttributeValue:@"PortholeCheckMode"] isEqual:@"off"]);
    assert([f.view accessibilityIsAttributeSettable:@"PortholeCheckMode"]);
    [f.view accessibilitySetValue:@"observe" forAttribute:@"PortholeCheckMode"];
    assert([[f.view accessibilityAttributeValue:@"PortholeCheckMode"] isEqual:@"observe"]);
    [f.window.nativeWindow makeFirstResponder:nil];
    NSUInteger from = f.client.sent.count;
    actOn(f);
    [child(f, 1) accessibilitySetValue:@[] forAttribute:NSAccessibilitySelectedRowsAttribute];
    [f.view accessibilityPerformAction:NSAccessibilityPressAction];
    assert(f.client.sent.count == from);
    assert(f.window.nativeWindow.firstResponder != f.view);   // the group's focus wasn't set either
    NSDictionary *stats = jsonOf([f.view accessibilityAttributeValue:@"PortholeCheckStats"]);
    assert([stats[@"refused"] isEqual:@7]);
    // A mode not one of the three is ignored.
    [f.view accessibilitySetValue:@"sneaky" forAttribute:@"PortholeCheckMode"];
    [f.view accessibilitySetValue:@3 forAttribute:@"PortholeCheckMode"];
    assert([[f.view accessibilityAttributeValue:@"PortholeCheckMode"] isEqual:@"observe"]);
    printf("  ok test_observe_refuses_every_act_and_counts_it\n");
}

// 10.10's methods, which AppKit calls directly from 10.10 on (RecaulkAccessibilityElement is
// NSAccessibilityElement there), and NSView's.
@interface NSObject (TenTenActing)
- (void)setAccessibilityValue:(id)value;
- (void)setAccessibilityFocused:(BOOL)focused;
- (void)setAccessibilitySelectedTextRange:(NSRange)range;
- (void)setAccessibilitySelectedRows:(NSArray *)rows;
- (BOOL)accessibilityPerformPress;
@end

static void actTheTenTenWay(Fixture f) {
    id send = child(f, 0), field = child(f, 1);
    (void)[send accessibilityPerformPress];
    [field setAccessibilityValue:@"typed"];
    [field setAccessibilitySelectedTextRange:NSMakeRange(1, 2)];
    [field setAccessibilityFocused:YES];
    [field setAccessibilitySelectedRows:@[]];
    [f.view setAccessibilityFocused:YES];
}

static void test_observe_refuses_the_ten_ten_way_in_too(void) {
    buildActs();
    Fixture f = served();
    [f.view accessibilitySetValue:@"observe" forAttribute:@"PortholeCheckMode"];
    [f.window.nativeWindow makeFirstResponder:nil];
    NSUInteger from = f.client.sent.count;
    actTheTenTenWay(f);
    assert(f.client.sent.count == from);
    assert(f.window.nativeWindow.firstResponder != f.view);
    assert([jsonOf([f.view accessibilityAttributeValue:@"PortholeCheckStats"])[@"refused"] isEqual:@6]);
    [f.view accessibilitySetValue:@"act" forAttribute:@"PortholeCheckMode"];
    from = f.client.sent.count;
    actTheTenTenWay(f);
    assert(SentSince(f, @"press", from) == 1 && SentSince(f, @"set_value", from) == 1);
    assert(SentSince(f, @"set_selection", from) == 1 && SentSince(f, @"focus_element", from) == 1);
    printf("  ok test_observe_refuses_the_ten_ten_way_in_too\n");
}

static void test_act_lets_them_through(void) {
    buildActs();
    Fixture f = served();
    [f.view accessibilitySetValue:@"act" forAttribute:@"PortholeCheckMode"];
    NSUInteger from = f.client.sent.count;
    actOn(f);
    assert(SentSince(f, @"press", from) == 1 && SentSince(f, @"set_value", from) == 1);
    assert(SentSince(f, @"set_selection", from) == 1 && SentSince(f, @"focus_element", from) == 1);
    assert([jsonOf([f.view accessibilityAttributeValue:@"PortholeCheckStats"])[@"refused"] isEqual:@0]);
    // And off, as ever.
    [f.view accessibilitySetValue:@"off" forAttribute:@"PortholeCheckMode"];
    from = f.client.sent.count;
    actOn(f);
    assert(SentSince(f, @"press", from) == 1 && SentSince(f, @"set_value", from) == 1);
    printf("  ok test_act_lets_them_through\n");
}

static void test_the_question_log_records_shape_never_content(void) {
    buildApp(@[@"t"], @[text(@"t", @"secret")]);
    Fixture f = served();
    id field = child(f, 0);
    (void)[field accessibilityAttributeValue:NSAccessibilityValueAttribute];   // off: not logged
    assert([jsonOf([f.view accessibilityAttributeValue:@"PortholeQuestionLog"]) count] == 0);
    [f.view accessibilitySetValue:@"observe" forAttribute:@"PortholeCheckMode"];
    fakeNow += 0.25;
    assert([[field accessibilityAttributeValue:NSAccessibilityValueAttribute] isEqual:@"secret"]);
    (void)[field accessibilityAttributeValue:NSAccessibilityStringForRangeParameterizedAttribute
                                forParameter:[NSValue valueWithRange:NSMakeRange(0, 3)]];
    (void)[field accessibilityAttributeValue:NSAccessibilityLineForIndexParameterizedAttribute forParameter:@2];
    (void)[field accessibilityAttributeValue:@"AXSomethingPrivate"];
    [field accessibilityPerformAction:NSAccessibilityPressAction];
    NSString *json = [f.view accessibilityAttributeValue:@"PortholeQuestionLog"];
    assert([json rangeOfString:@"secret"].location == NSNotFound && [json rangeOfString:@"sec"].location == NSNotFound);
    assert([json rangeOfString:@"Email"].location == NSNotFound);
    NSArray *log = jsonOf(json);
    assert(log.count == 5);
    assert([log[0] isEqual:(@{@"t": @250, @"ref": R(@"t"), @"q": @"AXValue", @"param": [NSNull null],
                              @"answer": @"string", @"length": @6, @"empty": @NO})]);
    assert([log[1][@"q"] isEqual:@"AXStringForRange"] && [log[1][@"param"] isEqual:@"range"]);
    assert([log[1][@"length"] isEqual:@3] && [log[1][@"answer"] isEqual:@"string"]);
    assert([log[2][@"param"] isEqual:@"index"] && [log[2][@"answer"] isEqual:@"number"]);
    assert([log[3][@"q"] isEqual:@"other"] && [log[3][@"answer"] isEqual:@"nil"] && [log[3][@"empty"] isEqual:@YES]);
    assert([log[4][@"q"] isEqual:@"AXPress"] && [log[4][@"answer"] isEqual:@"refused"]);
    // Leaving off again starts a new log.
    [f.view accessibilitySetValue:@"off" forAttribute:@"PortholeCheckMode"];
    [f.view accessibilitySetValue:@"act" forAttribute:@"PortholeCheckMode"];
    assert([jsonOf([f.view accessibilityAttributeValue:@"PortholeQuestionLog"]) count] == 0);
    printf("  ok test_the_question_log_records_shape_never_content\n");
}

static void test_the_linux_snapshot_is_asked_once_and_held_5_seconds(void) {
    buildApp(@[], @[]);
    Fixture f = served();
    linuxSnapshot = @{@"snapshot": @{@"ref": W, @"path": @"", @"role": @"frame", @"subrole": [NSNull null], @"named": @YES,
                                     @"states": @[], @"actions": @[], @"frame": [NSNull null], @"attrs": @[],
                                     @"text": [NSNull null], @"children": @[]}, @"partial": @YES};
    NSUInteger from = f.client.sent.count;
    assert([[f.view accessibilityAttributeValue:@"PortholeLinuxSnapshot"] isEqual:@"pending"]);
    assert([[f.view accessibilityAttributeValue:@"PortholeLinuxSnapshot"] isEqual:@"pending"]);
    assert(SentSince(f, @"snapshot", from) == 1);
    assert([[f.client.sent lastObject] isEqual:(@{@"op": @"snapshot", @"xid": @(Xid)})]);
    [f.client serveWith:^NSDictionary *(NSDictionary *r) {
        NSMutableDictionary *reply = [[serve(r) mutableCopy] autorelease];
        reply[@"id"] = @7;
        return reply;
    }];
    NSDictionary *held = jsonOf([f.view accessibilityAttributeValue:@"PortholeLinuxSnapshot"]);
    assert([held isEqual:linuxSnapshot]);   // the reply, without its id
    fakeNow += 4.9;
    assert([jsonOf([f.view accessibilityAttributeValue:@"PortholeLinuxSnapshot"]) isEqual:linuxSnapshot]);
    assert(SentSince(f, @"snapshot", from) == 1);
    fakeNow += 0.2;
    assert([[f.view accessibilityAttributeValue:@"PortholeLinuxSnapshot"] isEqual:@"pending"]);
    assert([[f.view accessibilityAttributeValue:@"PortholeLinuxSnapshot"] isEqual:@"pending"]);
    assert(SentSince(f, @"snapshot", from) == 2);
    // No answer (a timeout): asked again at the next read.
    [f.client serveWith:^NSDictionary *(NSDictionary *r) { (void)r; return nil; }];
    assert([[f.view accessibilityAttributeValue:@"PortholeLinuxSnapshot"] isEqual:@"pending"]);
    assert(SentSince(f, @"snapshot", from) == 3);
    printf("  ok test_the_linux_snapshot_is_asked_once_and_held_5_seconds\n");
}

static void test_check_mode_falls_back_to_off_after_10_minutes(void) {
    buildActs();
    Fixture f = served();
    [f.view accessibilitySetValue:@"observe" forAttribute:@"PortholeCheckMode"];
    fakeNow += 599;
    assert([[f.view accessibilityAttributeValue:@"PortholeCheckMode"] isEqual:@"observe"]);
    [f.view accessibilitySetValue:@"observe" forAttribute:@"PortholeCheckMode"];   // set again: 10 minutes from now
    fakeNow += 599;
    assert([[f.view accessibilityAttributeValue:@"PortholeCheckMode"] isEqual:@"observe"]);
    fakeNow += 2;
    assert([[f.view accessibilityAttributeValue:@"PortholeCheckMode"] isEqual:@"off"]);
    NSUInteger from = f.client.sent.count;
    [child(f, 0) accessibilityPerformAction:NSAccessibilityPressAction];
    assert(SentSince(f, @"press", from) == 1);
    printf("  ok test_check_mode_falls_back_to_off_after_10_minutes\n");
}

// Ruling R7: a tool reading every listed attribute of the group (Accessibility Inspector) never walks
// the tree or asks the service; the heavy attributes answer when asked by name.
static void test_reading_every_listed_attribute_of_the_group_is_cheap(void) {
    buildForm();
    Fixture f = served();
    NSArray *names = [f.view accessibilityAttributeNames];
    assert([names containsObject:@"PortholeCheckMode"]);
    for (NSString *heavy in @[@"PortholeInsideSnapshot", @"PortholeLinuxSnapshot", @"PortholeQuestionLog", @"PortholeCheckStats"])
        assert(![names containsObject:heavy]);
    NSUInteger from = f.client.sent.count, taken = PortholeAccessibilityInsideSnapshotsTaken();
    for (int pass = 0; pass < 3; pass++) {
        for (NSString *name in names) {
            (void)[f.view accessibilityAttributeValue:name];
            (void)[f.view accessibilityIsAttributeSettable:name];
        }
        fakeNow += 6;
    }
    assert(SentSince(f, @"snapshot", from) == 0);
    assert(PortholeAccessibilityInsideSnapshotsTaken() == taken);
    // Asked by name, they answer.
    assert([jsonOf([f.view accessibilityAttributeValue:@"PortholeInsideSnapshot"]) isKindOfClass:[NSDictionary class]]);
    assert(PortholeAccessibilityInsideSnapshotsTaken() == taken + 1);
    assert([[f.view accessibilityAttributeValue:@"PortholeLinuxSnapshot"] isEqual:@"pending"]);
    assert(SentSince(f, @"snapshot", from) == 1);
    printf("  ok test_reading_every_listed_attribute_of_the_group_is_cheap\n");
}

int main(void) {
    [NSApplication sharedApplication];
    @autoreleasepool {
        test_the_inside_snapshot_of_a_mirrored_window_is_string_free_and_shaped();
        test_names_outside_the_vocabulary_are_other();
        test_observe_refuses_every_act_and_counts_it();
        test_act_lets_them_through();
        test_observe_refuses_the_ten_ten_way_in_too();
        test_the_question_log_records_shape_never_content();
        test_the_linux_snapshot_is_asked_once_and_held_5_seconds();
        test_check_mode_falls_back_to_off_after_10_minutes();
        test_reading_every_listed_attribute_of_the_group_is_cheap();
    }
    printf("test_accessibility_snapshot: OK\n");
    return 0;
}
