// What a check reads from a Porthole window's accessibility group, and how the window keeps a
// looking check from acting: the inside snapshot (string-free, in Task 1's schema), the service's
// snapshot relayed, the check mode and the question log. A real window, a real mirror, a fake client.
#import "support/a11y_fixture.h"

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
    for (NSString *heavy in @[@"PortholeInsideSnapshot", @"PortholeLinuxSnapshot", @"PortholeQuestionLog", @"PortholeCheckStats",
                              @"PortholeLinuxRecord"])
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

// What `porthole check-a11y --record` reads: the service's records as the mirror holds them, the
// window's first, breadth first, each with its held children and its parent, as a subtree reply has them.
static void test_the_linux_record_is_the_held_records_window_first(void) {
    buildForm();
    Fixture f = served();
    NSArray *records = jsonOf([f.view accessibilityAttributeValue:@"PortholeLinuxRecord"]);
    NSMutableArray *refs = [NSMutableArray array];
    for (NSDictionary *r in records) [refs addObject:r[@"ref"]];
    assert([refs isEqual:(@[W, R(@"send"), R(@"list"), R(@"pw"), R(@"r0"), R(@"r1"), R(@"r2")])]);
    NSDictionary *w = records[0], *list = records[2], *row = records[4], *pw = records[3];
    assert([w[@"parent"] isEqual:[NSNull null]] && [w[@"children"] isEqual:(@[R(@"send"), R(@"list"), R(@"pw")])]);
    assert([list[@"children"] isEqual:(@[R(@"r0"), R(@"r1"), R(@"r2")])] && [list[@"role"] isEqual:@"AXList"]);
    assert([row[@"parent"] isEqual:R(@"list")] && [row[@"label"] isEqual:@"Alice"]);
    assert([row[@"extents"] isEqual:(@[@10, @20, @100, @30])]);
    assert(!pw[@"value"] && [pw[@"length"] isEqual:@6]);   // a password's text is never held
    // A window not held has no records.
    PortholeWindow *other = [[[PortholeWindow alloc] initWithSession:NULL wid:4 frame:NSMakeRect(0, 0, 10, 10) overrideRedirect:NO
                                                        parentTopLeft:NSZeroPoint title:@"" xid:0] autorelease];
    assert([jsonOf([other.nativeWindow.contentView accessibilityAttributeValue:@"PortholeLinuxRecord"]) isEqual:@[]]);
    printf("  ok test_the_linux_record_is_the_held_records_window_first\n");
}

// AppKit hands a question's name over in a string it may reuse for the next request (on 10.9,
// VoiceOver's names arrived torn: "Portho", "PortholeQuestionLog\\0..."). The log keeps the
// vocabulary's own word, never the asker's string.
static void test_the_question_log_keeps_its_own_copy_of_each_name(void) {
    buildApp(@[@"t"], @[text(@"t", @"secret")]);
    Fixture f = served();
    id field = child(f, 0);
    [f.view accessibilitySetValue:@"act" forAttribute:@"PortholeCheckMode"];
    NSMutableString *name = [NSMutableString stringWithString:NSAccessibilityValueAttribute];
    (void)[field accessibilityAttributeValue:name];
    NSMutableString *action = [NSMutableString stringWithString:NSAccessibilityPressAction];
    [field accessibilityPerformAction:action];
    [name setString:@"PortholeQuestionLog"];
    [action setString:@"Portho"];
    NSArray *log = jsonOf([f.view accessibilityAttributeValue:@"PortholeQuestionLog"]);
    assert(log.count == 2);
    assert([log[0][@"q"] isEqual:@"AXValue"]);
    assert([log[1][@"q"] isEqual:@"AXPress"]);
    printf("  ok test_the_question_log_keeps_its_own_copy_of_each_name\n");
}

// AppKit hands a set value in a buffer it reuses, as it hands names: an immutable string whose -copy
// is itself. The mode kept is the check's own word, never the asker's string.
@interface PortholeReusedBufferString : NSString {
@public
    unichar _chars[16];
    NSUInteger _length;
}
@end
@implementation PortholeReusedBufferString
- (NSUInteger)length { return _length; }
- (unichar)characterAtIndex:(NSUInteger)i { return _chars[i]; }
- (id)copyWithZone:(NSZone *)zone { (void)zone; return [self retain]; }
- (void)put:(NSString *)s { _length = s.length; [s getCharacters:_chars range:NSMakeRange(0, _length)]; }
@end

static void test_the_mode_is_kept_as_the_checks_own_word(void) {
    buildApp(@[@"t"], @[text(@"t", @"secret")]);
    Fixture f = served();
    PortholeReusedBufferString *asked = [[PortholeReusedBufferString alloc] init];
    [asked put:@"observe"];
    [f.view accessibilitySetValue:asked forAttribute:@"PortholeCheckMode"];
    [asked put:@"Portho"];
    [asked release];
    assert([[f.view accessibilityAttributeValue:@"PortholeCheckMode"] isEqual:@"observe"]);
    [f.view accessibilityPerformAction:NSAccessibilityPressAction];
    assert([jsonOf([f.view accessibilityAttributeValue:@"PortholeCheckStats"])[@"refused"] isEqual:@1]);
    printf("  ok test_the_mode_is_kept_as_the_checks_own_word\n");
}

// The question log keeps its last 50,000 entries; how many older ones it let go is counted, and told
// with the stats, so that a walk's cost isn't under-reported unsaid. A new log starts the count again.
static void test_the_question_log_counts_what_it_dropped(void) {
    buildApp(@[@"t"], @[text(@"t", @"secret")]);
    Fixture f = served();
    PortholeAccessibilityCheck *check = [[[PortholeAccessibilityCheck alloc] init] autorelease];
    [check setMode:@"observe"];
    for (NSUInteger i = 0; i < 50003; i++) [check noteQuestion:NSAccessibilityRoleAttribute ref:nil param:nil answer:@"x"];
    assert([check questionLog].count == 50000 && check.dropped == 3);
    [check setMode:@"off"];
    [check setMode:@"observe"];
    assert(check.dropped == 0);
    NSDictionary *stats = jsonOf([f.view accessibilityAttributeValue:@"PortholeCheckStats"]);
    assert([stats[@"dropped"] isEqual:@0]);
    printf("  ok test_the_question_log_counts_what_it_dropped\n");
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
        test_the_question_log_keeps_its_own_copy_of_each_name();
        test_the_mode_is_kept_as_the_checks_own_word();
        test_the_question_log_counts_what_it_dropped();
        test_the_linux_snapshot_is_asked_once_and_held_5_seconds();
        test_check_mode_falls_back_to_off_after_10_minutes();
        test_reading_every_listed_attribute_of_the_group_is_cheap();
        test_the_linux_record_is_the_held_records_window_first();
    }
    printf("test_accessibility_snapshot: OK\n");
    return 0;
}
