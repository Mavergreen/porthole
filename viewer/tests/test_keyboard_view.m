#import <Cocoa/Cocoa.h>
#import "PortholeClient.h"
#include <assert.h>

@interface PortholeView : NSView <NSTextInputClient>
@property(nonatomic) NSInteger wid;
@property(nonatomic) rds_session *session;
- (void)sendCombo:(NSArray *)mods keyname:(NSString *)keyname keyval:(uint32_t)keyval;
@end

@interface ReplacementView : PortholeView
@end

@implementation ReplacementView
- (NSSet *)replacedLinuxShortcuts { return [NSSet setWithObject:@"ctrl+n"]; }
@end

@interface KeyboardClient : PortholeClient
@property(nonatomic, retain) NSMutableArray *keys;
@end

@implementation KeyboardClient
- (void)sendPacket:(NSArray *)packet {
    if ([packet.firstObject isEqual:@"key-action"]) [_keys addObject:packet];
}
- (void)dealloc { [_keys release]; [super dealloc]; }
@end

@interface GuestKeymapFixture : NSObject <NSApplicationDelegate>
@property(nonatomic) BOOL usesGuestMacKeymap;
@property(nonatomic) BOOL usesGuestMacTextEditing;
@end
@implementation GuestKeymapFixture
@end

static NSEvent *repeatableKey(BOOL repeat, NSEventType kind, NSUInteger flags, NSString *characters, NSString *base, unsigned short code) {
    return [NSEvent keyEventWithType:kind location:NSZeroPoint modifierFlags:flags timestamp:0
                        windowNumber:0 context:nil characters:characters charactersIgnoringModifiers:base
                           isARepeat:repeat keyCode:code];
}

static NSEvent *key(NSEventType kind, NSUInteger flags, NSString *characters, NSString *base, unsigned short code) {
    return repeatableKey(NO, kind, flags, characters, base, code);
}

int main(void) {
    [NSApplication sharedApplication];
    @autoreleasepool {
        rds_callbacks callbacks = {0};
        KeyboardClient *client = [[[KeyboardClient alloc] initWithSocketPath:@"/unused" callbacks:&callbacks] autorelease];
        client.keys = [NSMutableArray array];
        PortholeView *view = [[[ReplacementView alloc] initWithFrame:NSMakeRect(0, 0, 200, 100)] autorelease];
        view.wid = 7;
        view.session = (rds_session *)client;
        [view keyDown:key(NSKeyDown, NSCommandKeyMask, @"f", @"f", 3)];
        [view keyUp:key(NSKeyUp, 0, @"f", @"f", 3)];
        assert(client.keys.count == 0);

        GuestKeymapFixture *keymap = [[[GuestKeymapFixture alloc] init] autorelease];
        [NSApp setDelegate:keymap];
        keymap.usesGuestMacKeymap = YES;
        [view keyDown:key(NSKeyDown, NSCommandKeyMask | NSNumericPadKeyMask, @"*", @"*", 67)];
        [view keyUp:key(NSKeyUp, 0, @"*", @"*", 67)];
        assert(client.keys.count == 4);
        assert([client.keys[0][2] isEqual:@"Meta_L"]);
        assert([client.keys[1][2] isEqual:@"KP_Multiply"]);
        assert([client.keys[1][4] isEqual:@[@"mod4"]]);
        assert([client.keys[3][2] isEqual:@"Meta_L"] && ![client.keys[3][3] boolValue]);
        [client.keys removeAllObjects];

        // A guest whose keymap takes Command but not Mac text editing (Gecko on Linux):
        // Command-Left and Option-Left still arrive as the Linux keys that do the same.
        NSString *arrow = [NSString stringWithFormat:@"%C", (unichar)NSLeftArrowFunctionKey];
        keymap.usesGuestMacTextEditing = NO;
        [view keyDown:key(NSKeyDown, NSCommandKeyMask, arrow, arrow, 123)];
        [view keyUp:key(NSKeyUp, 0, arrow, arrow, 123)];
        assert(client.keys.count == 2 && [client.keys[0][2] isEqual:@"Home"]);
        assert([client.keys[0][4] count] == 0);
        [client.keys removeAllObjects];
        [view keyDown:key(NSKeyDown, NSAlternateKeyMask, arrow, arrow, 123)];
        [view keyUp:key(NSKeyUp, 0, arrow, arrow, 123)];
        assert(client.keys.count == 4 && [client.keys[1][2] isEqual:@"Left"]);
        assert([client.keys[1][4] isEqual:@[@"control"]]);
        [client.keys removeAllObjects];
        [view keyDown:key(NSKeyDown, NSCommandKeyMask, @"k", @"k", 40)];
        [view keyUp:key(NSKeyUp, 0, @"k", @"k", 40)];
        assert(client.keys.count == 4 && [client.keys[1][2] isEqual:@"k"]);
        assert([client.keys[1][4] isEqual:@[@"mod4"]]);
        [client.keys removeAllObjects];
        // One that takes both (CLion's Mac keymap) gets Command-Left itself.
        keymap.usesGuestMacTextEditing = YES;
        [view keyDown:key(NSKeyDown, NSCommandKeyMask, arrow, arrow, 123)];
        [view keyUp:key(NSKeyUp, 0, arrow, arrow, 123)];
        assert(client.keys.count == 4 && [client.keys[1][2] isEqual:@"Left"]);
        assert([client.keys[1][4] isEqual:@[@"mod4"]]);
        [NSApp setDelegate:nil];
        [client.keys removeAllObjects];

        [view keyDown:key(NSKeyDown, NSControlKeyMask, @"\016", @"n", 45)];
        [view keyDown:repeatableKey(YES, NSKeyDown, 0, @"n", @"n", 45)];
        [view keyUp:key(NSKeyUp, 0, @"n", @"n", 45)];
        assert(client.keys.count == 0);
        [view keyDown:key(NSKeyDown, NSControlKeyMask | NSShiftKeyMask, @"\016", @"N", 45)];
        [view keyDown:repeatableKey(YES, NSKeyDown, NSControlKeyMask, @"\016", @"n", 45)];
        [view keyUp:key(NSKeyUp, 0, @"n", @"n", 45)];
        assert(client.keys.count == 2);
        assert([client.keys[0][2] isEqual:@"N"] && [client.keys[1][2] isEqual:@"N"]);
        [client.keys removeAllObjects];

        [view sendCombo:@[@"control"] keyname:@"n" keyval:'n'];
        assert(client.keys.count == 4 && [client.keys[1][2] isEqual:@"n"]);
        [client.keys removeAllObjects];

        [view keyDown:key(NSKeyDown, NSControlKeyMask, @"\003", @"c", 8)];
        [view keyUp:key(NSKeyUp, 0, @"c", @"c", 8)];
        assert(client.keys.count == 2);
        assert([client.keys[0][4] isEqual:@[@"control"]]);
        assert([client.keys[1][4] count] == 0);
        assert(![client.keys[1][3] boolValue]);

        [client.keys removeAllObjects];
        NSString *left = [NSString stringWithFormat:@"%C", (unichar)NSLeftArrowFunctionKey];
        [view keyDown:key(NSKeyDown, NSAlternateKeyMask, left, left, 123)];
        [view keyUp:key(NSKeyUp, 0, left, left, 123)];
        assert(client.keys.count == 4);
        assert([client.keys[0][2] isEqual:@"Control_L"]);
        assert([client.keys[1][2] isEqual:@"Left"]);
        assert([client.keys[2][2] isEqual:@"Left"] && ![client.keys[2][3] boolValue]);
        assert([client.keys[3][2] isEqual:@"Control_L"] && ![client.keys[3][3] boolValue]);

        [client.keys removeAllObjects];
        [view setMarkedText:@"e" selectedRange:NSMakeRange(1, 0) replacementRange:NSMakeRange(NSNotFound, 0)];
        assert([view hasMarkedText] && client.keys.count == 0);
        [view keyDown:key(NSKeyDown, NSAlternateKeyMask, left, left, 123)];
        assert([view hasMarkedText] && client.keys.count == 0);
        [view insertText:@"é" replacementRange:NSMakeRange(NSNotFound, 0)];
        assert(![view hasMarkedText] && client.keys.count == 2);
        assert([client.keys[0][2] isEqual:@"U00E9"]);

        [client.keys removeAllObjects];
        [view keyDown:key(NSKeyDown, NSAlternateKeyMask, @"€", @"2", 19)];
        [view keyUp:key(NSKeyUp, 0, @"2", @"2", 19)];
        assert(client.keys.count == 2 && [client.keys[0][2] isEqual:@"U20AC"]);
        assert([client.keys[0][4] count] == 0 && ![client.keys[1][3] boolValue]);

        [client.keys removeAllObjects];
        [view keyDown:key(NSKeyDown, NSControlKeyMask, @"\003", @"c", 8)];
        [view resignFirstResponder];
        [view keyUp:key(NSKeyUp, 0, @"c", @"c", 8)];
        assert(client.keys.count == 2 && ![client.keys[1][3] boolValue]);
        assert([client.keys[1][4] count] == 0);

    }
    puts("keyboard view wire OK");
}
