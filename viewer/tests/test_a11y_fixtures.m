// Every committed accessibility fixture (tests/fixtures/a11y/<toolkit>-<name>.json: a window's
// service records, scrambled) fed to a real mirror and window headless, as the service would answer
// them: the window's inside snapshot must be its golden (<toolkit>-<name>.inside.json), frames taken
// from the window's top left so that where the window lands on this screen doesn't matter.
// PORTHOLE_REGEN_GOLDEN=1 writes the goldens afresh; tests/base/test_a11y_check.py then runs every
// check over each golden and the fixture's Linux side (tests/fixtures/a11y/README.md).
#import "support/a11y_fixture.h"

static NSDictionary *fixtureApp;      // ref -> record, with its children's refs
static NSString *fixtureWindow;       // the window's ref: the first record's

// The service, answering from the fixture.
static NSDictionary *serveFixture(NSDictionary *r) {
    NSString *op = r[@"op"], *ref = r[@"ref"];
    if ([op isEqual:@"window"])
        return [r[@"xid"] isEqual:@(Xid)] ? @{@"ref": fixtureWindow, @"element": fixtureApp[fixtureWindow]} : @{@"ref": [NSNull null]};
    if ([op isEqual:@"provisional"]) return @{@"records": @[]};
    if ([op isEqual:@"element"]) return fixtureApp[ref] ? @{@"element": fixtureApp[ref]} : @{@"gone": @YES};
    if ([op isEqual:@"subtree"]) {
        NSMutableArray *records = [NSMutableArray array], *queue = [NSMutableArray arrayWithObject:ref];
        NSMutableDictionary *parents = [NSMutableDictionary dictionary];
        while (queue.count) {
            NSString *at = queue[0];
            [queue removeObjectAtIndex:0];
            NSMutableDictionary *record = [[fixtureApp[at] mutableCopy] autorelease];
            if (!record) continue;
            record[@"parent"] = parents[at] ?: [NSNull null];
            [records addObject:record];
            for (NSString *kid in record[@"children"]) { parents[kid] = at; [queue addObject:kid]; }
        }
        return records.count ? @{@"records": records, @"truncated": @NO} : @{@"gone": @YES};
    }
    if ([op isEqual:@"extents"]) {
        NSMutableDictionary *extents = [NSMutableDictionary dictionary];
        NSMutableArray *gone = [NSMutableArray array];
        for (NSString *at in r[@"refs"]) {
            if (fixtureApp[at]) extents[at] = fixtureApp[at][@"extents"] ?: [NSNull null];
            else [gone addObject:at];
        }
        return @{@"extents": extents, @"gone": gone, @"late": @[]};
    }
    if ([op isEqual:@"text"]) return fixtureApp[ref][@"value"] ? @{@"text": fixtureApp[ref][@"value"]} : @{@"gone": @YES};
    return @{@"ok": @YES};
}

// The snapshot with every frame from the root's top left.
static NSDictionary *fromTopLeft(NSDictionary *n, double x, double y) {
    NSMutableDictionary *out = [[n mutableCopy] autorelease];
    NSArray *frame = n[@"frame"];
    if ([frame isKindOfClass:[NSArray class]])
        out[@"frame"] = @[@([frame[0] doubleValue] - x), @([frame[1] doubleValue] - y), frame[2], frame[3]];
    NSMutableArray *kids = [NSMutableArray array];
    for (NSDictionary *c in n[@"children"]) [kids addObject:fromTopLeft(c, x, y)];
    out[@"children"] = kids;
    return out;
}

// JSON with sorted keys, a node's lists of words on one line: a golden diffs well.
static void appendJSON(NSMutableString *out, id o, NSString *indent) {
    if ([o isKindOfClass:[NSDictionary class]]) {
        NSArray *keys = [[o allKeys] sortedArrayUsingSelector:@selector(compare:)];
        if (!keys.count) { [out appendString:@"{}"]; return; }
        NSString *inner = [indent stringByAppendingString:@" "];
        [out appendString:@"{\n"];
        for (NSUInteger i = 0; i < keys.count; i++) {
            [out appendFormat:@"%@", inner];
            appendJSON(out, keys[i], inner);
            [out appendString:@": "];
            appendJSON(out, o[keys[i]], inner);
            [out appendString:i + 1 < keys.count ? @",\n" : @"\n"];
        }
        [out appendFormat:@"%@}", indent];
        return;
    }
    if ([o isKindOfClass:[NSArray class]]) {
        BOOL flat = YES;
        for (id item in o) if ([item isKindOfClass:[NSDictionary class]] || [item isKindOfClass:[NSArray class]]) flat = NO;
        if (flat) {
            [out appendString:@"["];
            for (NSUInteger i = 0; i < [o count]; i++) {
                if (i) [out appendString:@", "];
                appendJSON(out, o[i], indent);
            }
            [out appendString:@"]"];
            return;
        }
        NSString *inner = [indent stringByAppendingString:@" "];
        [out appendString:@"[\n"];
        for (NSUInteger i = 0; i < [o count]; i++) {
            [out appendString:inner];
            appendJSON(out, o[i], inner);
            [out appendString:i + 1 < [o count] ? @",\n" : @"\n"];
        }
        [out appendFormat:@"%@]", indent];
        return;
    }
    // A fraction in full (NSJSONSerialization's shorter form doesn't read back as the same number).
    if ([o isKindOfClass:[NSNumber class]] && CFGetTypeID((CFTypeRef)o) != CFBooleanGetTypeID() &&
        strchr("fd", *[o objCType])) {
        [out appendFormat:@"%.17g", [o doubleValue]];
        return;
    }
    NSData *data = [NSJSONSerialization dataWithJSONObject:@[o] options:0 error:NULL];
    NSString *one = [[[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] autorelease];
    one = [one stringByReplacingOccurrencesOfString:@"\\/" withString:@"/"];   // a ref's slashes, as written
    [out appendString:[one substringWithRange:NSMakeRange(1, one.length - 2)]];
}

static NSDictionary *findRole(NSDictionary *n, NSString *role) {
    if ([n[@"role"] isEqual:role]) return n;
    for (NSDictionary *c in n[@"children"]) { NSDictionary *at = findRole(c, role); if (at) return at; }
    return nil;
}

// The fixture's window, fed to the mirror until it asks for nothing more; its inside snapshot.
static NSDictionary *insideOf(NSDictionary *fixture) {
    NSArray *records = fixture[@"records"];
    NSMutableDictionary *byRef = [NSMutableDictionary dictionary];
    for (NSDictionary *r in records) if (!byRef[r[@"ref"]]) byRef[r[@"ref"]] = r;
    [fixtureApp release];
    fixtureApp = [byRef copy];
    [fixtureWindow release];
    fixtureWindow = [records[0][@"ref"] copy];
    NSArray *size = fixture[@"window"][@"size"];
    if (size.count != 2) size = [records[0][@"extents"] subarrayWithRange:NSMakeRange(2, 2)];

    FakeClient *client = [[[FakeClient alloc] init] autorelease];
    PortholeAccessibilityMirror *mirror = [[[PortholeAccessibilityMirror alloc] initWithClient:client] autorelease];
    PortholeWindow *window = [[[PortholeWindow alloc] initWithSession:NULL wid:3
        frame:NSMakeRect(0, 0, [size[0] doubleValue], [size[1] doubleValue]) overrideRedirect:NO
        parentTopLeft:NSZeroPoint title:@"" xid:Xid] autorelease];
    __block PortholeWindow *w = window;
    mirror.changed = ^(NSString *ref, NSString *what) { [w accessibilityChanged:ref what:what claim:NO]; };
    fakeNow = 1000;
    mirror.clock = ^NSTimeInterval { return fakeNow; };
    PortholeAccessibilityPostNotification = ignorePost;
    window.accessibilityMirror = mirror;
    NSView *view = window.nativeWindow.contentView;
    NSDictionary *(^answer)(NSDictionary *) = ^NSDictionary *(NSDictionary *r) { return serveFixture(r); };
    [client serveWith:answer];
    for (int round = 0; round < 50; round++) {
        NSUInteger asked = client.sent.count;
        (void)PortholeAccessibilityInsideSnapshot(view);
        [client serveWith:answer];
        if (client.sent.count == asked) break;
        assert(round < 49);   // the mirror settles
    }
    NSDictionary *inside = PortholeAccessibilityInsideSnapshot(view);
    window.accessibilityMirror = nil;
    mirror.changed = nil;
    return inside;
}

static void test_every_fixture_reads_as_its_golden(void) {
    NSString *dir = @PORTHOLE_A11Y_FIXTURES;
    BOOL regen = [[[[NSProcessInfo processInfo] environment] objectForKey:@"PORTHOLE_REGEN_GOLDEN"] isEqual:@"1"];
    NSUInteger checked = 0;
    NSArray *names = [[[NSFileManager defaultManager] contentsOfDirectoryAtPath:dir error:NULL]
                      sortedArrayUsingSelector:@selector(compare:)];
    for (NSString *name in names) {
        if (![name hasSuffix:@".json"] || [name hasSuffix:@".inside.json"] || [name hasSuffix:@".expect.json"]) continue;
        @autoreleasepool {
            NSString *path = [dir stringByAppendingPathComponent:name];
            NSDictionary *fixture = [NSJSONSerialization JSONObjectWithData:[NSData dataWithContentsOfFile:path] options:0 error:NULL];
            assert([fixture[@"records"] count] > 0);
            NSDictionary *inside = insideOf(fixture);
            assert(inside);
            assertStringFree(inside, vocabulary());
            NSArray *root = inside[@"frame"];
            NSDictionary *got = fromTopLeft(inside, [root[0] doubleValue], [root[1] doubleValue]);
            NSString *golden = [[path stringByDeletingPathExtension] stringByAppendingString:@".inside.json"];
            if (regen) {
                NSMutableString *text = [NSMutableString string];
                appendJSON(text, got, @"");
                [text appendString:@"\n"];
                assert([text writeToFile:golden atomically:YES encoding:NSUTF8StringEncoding error:NULL]);
            }
            NSData *data = [NSData dataWithContentsOfFile:golden];
            if (!data) {
                fprintf(stderr, "%s: no golden; run with PORTHOLE_REGEN_GOLDEN=1\n", name.UTF8String);
                assert(0);
            }
            NSDictionary *want = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
            if (![got isEqual:want]) {
                NSMutableString *text = [NSMutableString string];
                appendJSON(text, got, @"");
                fprintf(stderr, "%s: differs from its golden; now:\n%s\n", name.UTF8String, text.UTF8String);
                assert(0);
            }
            if ([name isEqualToString:@"chromium-composer-linebreak.json"]) {
                // Signal's composer, a Shift-Return line break in it: one text area of two lines, its
                // text the ten characters its blocks were put together into (eleven UTF-16 units on
                // the Mac: the emoji counts two), the caret after the second line's first.
                NSDictionary *area = findRole(got, @"AXTextArea");
                assert(area && [area[@"text"][@"length"] isEqual:@11] && [area[@"text"][@"lines"] isEqual:@2]);
                assert([area[@"text"][@"selection"] isEqual:(@[@4, @0])] && [area[@"children"] count] == 0);
                assert([area[@"states"] containsObject:@"editable"]);
            }
            checked++;
        }
    }
    assert(checked > 0);
    printf("  ok test_every_fixture_reads_as_its_golden (%lu)\n", (unsigned long)checked);
}

int main(void) {
    [NSApplication sharedApplication];
    @autoreleasepool {
        test_every_fixture_reads_as_its_golden();
    }
    printf("test_a11y_fixtures: OK\n");
    return 0;
}
