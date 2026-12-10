// A mirrored Porthole window for the accessibility tests: a fake service app (`app`, refs ":1.2/<name>"),
// a fake client that answers only when served, a real mirror and a real PortholeWindow; and checks
// that a snapshot is string-free (every string a vocabulary word, a ref or a path).
#import <Cocoa/Cocoa.h>
#import "PortholeWindow.h"
#import "PortholeAccessibilityElement.h"
#import "PortholeAccessibilityMirror.h"
#import "PortholeAccessibilitySnapshot.h"
#include <assert.h>
#include <stdio.h>

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wunused-function"
#pragma clang diagnostic ignored "-Wunused-variable"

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

#pragma clang diagnostic pop
