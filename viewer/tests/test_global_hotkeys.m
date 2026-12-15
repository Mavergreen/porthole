// The global hotkeys an app's menu manifest declares (keyboard.globalHotkeys).
#import <Foundation/Foundation.h>
#import <Carbon/Carbon.h>
#import "PortholeGlobalHotkeys.h"
#include <assert.h>
#include <stdio.h>

static NSArray *parse(NSDictionary *hotkeys) { return PortholeGlobalHotkeysFromOptions(@{@"globalHotkeys": hotkeys}); }

static void test_a_send_hotkey_parses(void) {
    NSArray *h = parse(@{@"cmd+shift+l": @{@"send": @"ctrl+shift+l"}});
    assert(h.count == 1);
    PortholeGlobalHotkey *k = h[0];
    assert(k.keyCode == kVK_ANSI_L && k.carbonModifiers == (cmdKey | shiftKey));
    assert([k.chord isEqualToString:@"cmd+shift+l"] && [k.send isEqualToString:@"ctrl+shift+l"]);
    assert(!k.popup && k.run == nil);
    printf("ok test_a_send_hotkey_parses\n");
}

static void test_popup_is_kept(void) {
    PortholeGlobalHotkey *k = parse(@{@"cmd+shift+space": @{@"send": @"ctrl+shift+space", @"popup": @YES}})[0];
    assert(k.keyCode == kVK_Space && k.carbonModifiers == (cmdKey | shiftKey) && k.popup);
    printf("ok test_popup_is_kept\n");
}

static void test_a_run_hotkey_needs_an_absolute_path(void) {
    NSArray *h = parse(@{@"cmd+backslash": @{@"run": @"/abs/x"}});
    PortholeGlobalHotkey *k = h.count ? h[0] : nil;
    assert(h.count == 1 && [k.run isEqualToString:@"/abs/x"] && k.send == nil);
    assert(parse(@{@"cmd+backslash": @{@"run": @"x"}}).count == 0);
    assert(parse(@{@"cmd+backslash": @{@"run": @""}}).count == 0);
    printf("ok test_a_run_hotkey_needs_an_absolute_path\n");
}

static void test_backslash_parses(void) {
    PortholeGlobalHotkey *k = parse(@{@"cmd+backslash": @{@"run": @"/abs/x"}})[0];
    assert(k.keyCode == kVK_ANSI_Backslash && k.carbonModifiers == cmdKey);
    UInt32 code = 0, mods = 0;
    assert(PortholeParseChord(@"ctrl+alt+comma", &code, &mods) && code == kVK_ANSI_Comma && mods == (controlKey | optionKey));
    assert(PortholeParseChord(@"cmd+7", &code, &mods) && code == kVK_ANSI_7);
    printf("ok test_backslash_parses\n");
}

static void test_old_boolean_option_registers_nothing(void) {
    assert(PortholeGlobalHotkeysFromOptions(@{@"globalHotkeys": @YES}).count == 0);
    assert(PortholeGlobalHotkeysFromOptions(@{@"globalHotkeys": @NO}).count == 0);
    assert(PortholeGlobalHotkeysFromOptions(@{}).count == 0);
    assert(PortholeGlobalHotkeysFromOptions(nil).count == 0);
    assert(PortholeGlobalHotkeysFromOptions(@[@"not a dict"]).count == 0);
    printf("ok test_old_boolean_option_registers_nothing\n");
}

static void test_a_chord_without_command_control_or_option_is_dropped(void) {
    for (NSString *chord in @[@"shift+space", @"space", @"cmd+bogus", @"cmd+shift", @"", @"cmd+a+b"])
        assert(parse(@{chord: @{@"send": @"ctrl+a"}}).count == 0);
    printf("ok test_a_chord_without_command_control_or_option_is_dropped\n");
}

static void test_an_entry_with_neither_send_nor_run_is_dropped(void) {
    assert(parse(@{@"cmd+shift+l": @{}}).count == 0);
    assert(parse(@{@"cmd+shift+l": @{@"send": @"ctrl+l", @"run": @"/abs/x"}}).count == 0);
    assert(parse(@{@"cmd+shift+l": @"ctrl+l"}).count == 0);
    assert(parse(@{@"cmd+shift+l": @{@"send": @""}}).count == 0);
    printf("ok test_an_entry_with_neither_send_nor_run_is_dropped\n");
}

static void test_entries_come_in_chord_order(void) {
    NSArray *h = parse(@{@"cmd+shift+space": @{@"send": @"ctrl+shift+space"}, @"cmd+backslash": @{@"run": @"/x"},
                         @"cmd+shift+l": @{@"send": @"ctrl+shift+l"}});
    assert(h.count == 3);
    PortholeGlobalHotkey *first = h[0], *last = h[2];
    assert([first.chord isEqualToString:@"cmd+backslash"] && [last.chord isEqualToString:@"cmd+shift+space"]);
    printf("ok test_entries_come_in_chord_order\n");
}

int main(void) {
    @autoreleasepool {
        test_a_send_hotkey_parses();
        test_popup_is_kept();
        test_a_run_hotkey_needs_an_absolute_path();
        test_backslash_parses();
        test_old_boolean_option_registers_nothing();
        test_a_chord_without_command_control_or_option_is_dropped();
        test_an_entry_with_neither_send_nor_run_is_dropped();
        test_entries_come_in_chord_order();
        printf("test_global_hotkeys: OK\n");
    }
    return 0;
}
