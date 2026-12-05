#import <Cocoa/Cocoa.h>
#import "PortholeKeyboard.h"
#include <assert.h>

static NSEvent *event(NSUInteger flags, NSString *characters, NSString *base) {
    return [NSEvent keyEventWithType:NSKeyDown location:NSZeroPoint modifierFlags:flags
                          timestamp:0 windowNumber:0 context:nil characters:characters
         charactersIgnoringModifiers:base isARepeat:NO keyCode:0];
}

int main(void) {
    @autoreleasepool {
        assert(!PortholeRawKey(event(NSCommandKeyMask, @"f", @"f")));
        assert([PortholeShortcutChord(@"F", NSCommandKeyMask | NSShiftKeyMask) isEqual:@"cmd+shift+f"]);
        assert([PortholeShortcutChord(@",", NSCommandKeyMask) isEqual:@"cmd+comma"]);
        assert(!PortholeShortcutChord(@"c", NSControlKeyMask));
        assert(!PortholeRawKey(event(NSCommandKeyMask | NSControlKeyMask, @"c", @"c")));
        NSDictionary *find = @{@"cmd+shift+f": @"ctrl+shift+f"};
        assert(PortholeLiveMenuModifiers(@"f", NSControlKeyMask | NSShiftKeyMask, find)
            == (NSCommandKeyMask | NSShiftKeyMask));
        assert(PortholeLiveMenuModifiers(@"f", NSControlKeyMask, find) == 0);
        assert(PortholeLiveMenuModifiers(@"f", NSCommandKeyMask | NSControlKeyMask, find)
            == (NSCommandKeyMask | NSControlKeyMask));
        NSDictionary *replacements = @{@"cmd+n": @"ctrl+n", @"cmd+comma": @"ctrl+comma",
            @"cmd+alt+c": @"ctrl+alt+c", @"cmd+v": @"@quit", @"n": @"ctrl+x",
            @"cmd+commma": @"ctrl+x", @"cmd+cmd": @"ctrl+x", @"cmd+o": @"alt+o",
            @"cmd+x": @"ctrl+bogus"};
        NSSet *blocked = PortholeReplacedLinuxShortcuts(replacements);
        assert(([blocked isEqualToSet:[NSSet setWithArray:@[@"ctrl+n", @"ctrl+comma", @"ctrl+alt+c"]]]));
        assert([PortholeLinuxShortcutChord(@"N", NSControlKeyMask | NSShiftKeyMask)
            isEqual:@"ctrl+shift+n"]);
        assert([PortholeLinuxShortcutChord(@",", NSControlKeyMask) isEqual:@"ctrl+comma"]);
        assert(!PortholeLinuxShortcutChord(@"n", NSControlKeyMask | NSCommandKeyMask));
        assert(!PortholeLinuxShortcutChord(@"n", 0));
        assert([PortholeGuestCommandKeysym(event(NSCommandKeyMask, @"k", @"k")) isEqual:@"k"]);
        assert([PortholeGuestCommandKeysym(event(NSCommandKeyMask | NSNumericPadKeyMask, @"*", @"*")) isEqual:@"KP_Multiply"]);
        assert([PortholeGuestCommandKeysym(event(NSCommandKeyMask, @"*", @"*")) isEqual:@"asterisk"]);
        assert(!PortholeGuestCommandKeysym(event(NSControlKeyMask, @"k", @"k")));
        PortholeKeyStroke *interrupt = PortholeRawKey(event(NSControlKeyMask, @"\003", @"c"));
        assert([interrupt.name isEqual:@"c"] && [interrupt.modifiers isEqual:@[@"control"]]);

        NSString *left = [NSString stringWithFormat:@"%C", (unichar)NSLeftArrowFunctionKey];
        PortholeKeyStroke *word = [PortholeEditingKeys(event(NSAlternateKeyMask | NSShiftKeyMask, left, left)) firstObject];
        assert([word.name isEqual:@"Left"] && [word.modifiers isEqual:(@[@"shift", @"control"])]);
        PortholeKeyStroke *line = [PortholeEditingKeys(event(NSCommandKeyMask | NSShiftKeyMask, left, left)) firstObject];
        assert([line.name isEqual:@"Home"] && [line.modifiers isEqual:@[@"shift"]]);
        assert(PortholeEditingKeys(event(NSCommandKeyMask | NSControlKeyMask, left, left)).count == 0);
        assert(PortholeEditingKeys(event(NSCommandKeyMask, @"\177", @"\177")).count == 0);

        NSArray *text = PortholeCommittedKeys(@"é€😀");
        assert(text.count == 3);
        assert([[(PortholeKeyStroke *)text[0] name] isEqual:@"U00E9"]);
        assert([[(PortholeKeyStroke *)text[1] name] isEqual:@"U20AC"]);
        assert([[(PortholeKeyStroke *)text[2] name] isEqual:@"U1F600"]);
        assert([(PortholeKeyStroke *)text[2] keyval] == 0x0101F600);
        assert(PortholeShouldInterpretText(event(NSAlternateKeyMask, @"", @"e")));
        assert(PortholeShouldInterpretText(event(0, @"z", @"z")));
        assert(!PortholeShouldInterpretText(event(NSControlKeyMask, @"\003", @"c")));
        assert(!PortholeShouldInterpretText(event(NSAlternateKeyMask, left, left)));
    }
    puts("keyboard routing OK");
}
