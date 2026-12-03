#import "PortholeNativeUIPresenter.h"
#include <assert.h>

static NSWindow *window(NSRect frame) {
    return [[[NSWindow alloc] initWithContentRect:frame
                                        styleMask:NSTitledWindowMask
                                          backing:NSBackingStoreBuffered defer:NO] autorelease];
}

int main(void) {
    [NSApplication sharedApplication];
    @autoreleasepool {
        NSWindow *first = window(NSMakeRect(180, 180, 500, 360));
        NSWindow *second = window(NSMakeRect(230, 230, 500, 360));
        [first orderBack:nil];
        [second orderFront:nil];
        NSDictionary *owners = @{@"alpha":first,@"bravo":second};
        NSUInteger firstViews = [[first.contentView subviews] count];
        NSUInteger secondViews = [[second.contentView subviews] count];
        PortholeNativeUIPresenter *presenter = [[[PortholeNativeUIPresenter alloc] init] autorelease];
        NSDictionary *form = @{@"request_id":@"012345678901234567890123456789ab", @"kind":@"form",
          @"scope":@"window",@"owner":@"bravo",@"title":@"Export",
          @"fields":@[@{@"id":@"metadata",@"type":@"bool",@"label":@"Include metadata",@"initial":@YES}],
          @"actions":@[@{@"id":@"save",@"label":@"Save",@"default":@YES},
                       @{@"id":@"cancel",@"label":@"Cancel",@"cancel":@YES}]};
        __block NSString *outcome = nil;
        [presenter presentRequest:form parent:owners[form[@"owner"]]
                       completion:^(NSDictionary *response) { outcome = [response[@"outcome"] copy]; }];
        assert(first.attachedSheet == nil);
        assert(second.attachedSheet.sheetParent == second);
        assert([[first.contentView subviews] count] == firstViews);
        assert([[second.contentView subviews] count] == secondViews + 1);
        NSMutableDictionary *conflict = [form mutableCopy];
        conflict[@"request_id"] = @"fedcba9876543210fedcba9876543210";
        __block NSString *conflictOutcome = nil;
        [presenter presentRequest:conflict parent:second
                       completion:^(NSDictionary *response) { conflictOutcome = [response[@"outcome"] copy]; }];
        assert([conflictOutcome isEqual:@"cancelled"]);
        [conflictOutcome release];
        [conflict release];
        [presenter cancelRequest:form[@"request_id"]];
        assert([outcome isEqual:@"cancelled"]);
        assert(second.attachedSheet == nil);
        assert([[second.contentView subviews] count] == secondViews);
        [outcome release]; outcome = nil;

        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.3]];
        NSMutableDictionary *escapeForm = [form mutableCopy];
        escapeForm[@"title"] = @"Remember selection";
        escapeForm[@"actions"] = @[@{@"id":@"save",@"label":@"Save",@"default":@YES},
                                     @{@"id":@"skip",@"label":@"Skip"}];
        escapeForm[@"escape_action"] = @"skip";
        __block NSDictionary *result = nil;
        [presenter presentRequest:escapeForm parent:second
                       completion:^(NSDictionary *response) { result = [response copy]; }];
        NSWindow *sheet = second.attachedSheet;
        assert([sheet.title isEqual:@"Remember selection"]);
        NSEvent *escape = [NSEvent keyEventWithType:NSKeyDown location:NSZeroPoint modifierFlags:0
                 timestamp:0 windowNumber:sheet.windowNumber context:nil characters:@"\033"
                 charactersIgnoringModifiers:@"\033" isARepeat:NO keyCode:53];
        assert([sheet performKeyEquivalent:escape]);
        assert([result[@"action_id"] isEqual:@"skip"]);
        assert([result[@"values"][@"metadata"] isEqual:@YES]);
        [result release];
        [escapeForm release];

        [presenter presentRequest:form parent:nil
                       completion:^(NSDictionary *response) { outcome = [response[@"outcome"] copy]; }];
        assert([outcome isEqual:@"unavailable"]);
        [outcome release];
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.3]];
        NSColorPanel *colorPanel = [NSColorPanel sharedColorPanel];
        NSColor *originalColor = [[colorPanel.color copy] autorelease];
        BOOL originalAlpha = colorPanel.showsAlpha;
        NSMutableDictionary *color = [form mutableCopy];
        color[@"kind"] = @"color";
        color[@"fields"] = @[@{@"id":@"color", @"type":@"color", @"label":@"Color",
                              @"initial":@[@65535, @0, @0, @12345], @"alpha":@YES}];
        result = nil;
        [presenter presentRequest:color parent:second completion:^(NSDictionary *response) {
            result = [response copy];
        }];
        assert(second.attachedSheet == colorPanel);
        assert(colorPanel.showsAlpha);
        colorPanel.color = [NSColor colorWithSRGBRed:0 green:1 blue:0 alpha:54321.0/65535.0];
        [(NSButton *)[colorPanel.defaultButtonCell controlView] performClick:nil];
        assert([result[@"outcome"] isEqual:@"accepted"]);
        assert(([result[@"values"][@"color"] isEqual:@[@0,@65535,@0,@54321]]));
        assert([colorPanel.color isEqual:originalColor]);
        assert(colorPanel.showsAlpha == originalAlpha);
        [result release];

        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.3]];
        result = nil;
        [presenter presentRequest:color parent:second completion:^(NSDictionary *response) {
            result = [response copy];
        }];
        assert(second.attachedSheet == colorPanel);
        colorPanel.color = [NSColor blueColor];
        [presenter cancelRequest:color[@"request_id"]];
        assert([result[@"outcome"] isEqual:@"cancelled"]);
        assert(result[@"values"] == nil);
        assert([colorPanel.color isEqual:originalColor]);
        [result release];
        [color release];
        [first orderOut:nil];
        [second orderOut:nil];
        printf("native_ui_presenter: OK\n");
    }
}
