#import "PortholeNativeUIPresenter.h"
#import "PortholeNativeUIRequest.h"
#include <assert.h>

static NSView *findView(NSView *view, Class type, BOOL editable) {
    if ([view isKindOfClass:type] &&
        (type != [NSTextField class] || [(NSTextField *)view isEditable] == editable)) return view;
    for (NSView *child in view.subviews) {
        NSView *result = findView(child, type, editable);
        if (result) return result;
    }
    return nil;
}

int main(void) {
    [NSApplication sharedApplication];
    @autoreleasepool {
        NSDictionary *font = @{
            @"request_id":@"012345678901234567890123456789ab", @"kind":@"font",
            @"scope":@"window", @"owner":@"parent", @"title":@"Pick a test font",
            @"postscript_names":@{@"regular":@"Helvetica", @"review":@"Helvetica-Bold",
                                  @"unknown":@"DefinitelyAbsentPortholeTestFace"},
            @"fields":@[@{@"id":@"face", @"type":@"choice", @"label":@"Face",
                @"options":@[@{@"id":@"regular", @"label":@"First"},
                             @{@"id":@"review", @"label":@"Second"},
                             @{@"id":@"unknown", @"label":@"Unavailable"}],
                @"initial":@"regular"},
                @{@"id":@"size", @"type":@"integer", @"label":@"Size",
                    @"initial":@13312, @"min":@1024, @"max":@524288}],
            @"actions":@[@{@"id":@"1", @"label":@"Choose", @"default":@YES},
                         @{@"id":@"0", @"label":@"Cancel", @"cancel":@YES}]
        };
        assert(PortholeValidateNativeUIRequest(font));
        assert(!PortholeValidateNativeUIValues(font, @"1", @{@"face":@"review", @"size":@0}));
        NSMutableDictionary *malformed = [[font mutableCopy] autorelease];
        malformed[@"postscript_names"] = @{@"regular":@"Helvetica"};
        assert(!PortholeValidateNativeUIRequest(malformed));
        malformed[@"postscript_names"] = @{@"regular":@"Helvetica", @"review":@"Helvetica-Bold",
                                            @"unknown":@"Not a valid PostScript name"};
        assert(!PortholeValidateNativeUIRequest(malformed));

        NSWindow *parent = [[[NSWindow alloc] initWithContentRect:NSMakeRect(180, 180, 500, 360)
            styleMask:NSTitledWindowMask backing:NSBackingStoreBuffered defer:NO] autorelease];
        [parent orderFront:nil];
        PortholeNativeUIPresenter *presenter = [[[PortholeNativeUIPresenter alloc] init] autorelease];
        __block NSDictionary *response = nil;
        void (^complete)(NSDictionary *) = ^(NSDictionary *result) { response = [result copy]; };
        [presenter presentRequest:font parent:parent completion:complete];
        NSWindow *sheet = parent.attachedSheet;
        assert(sheet);
        NSPopUpButton *faces = (NSPopUpButton *)findView(sheet.contentView, [NSPopUpButton class], NO);
        assert(faces.numberOfItems == 2);
        assert([faces.selectedItem.representedObject isEqual:@"regular"]);
        NSFont *itemFont = [[faces itemAtIndex:1].attributedTitle attribute:NSFontAttributeName
                                          atIndex:0 effectiveRange:NULL];
        assert([itemFont.fontName isEqual:@"Helvetica-Bold"]);
        [faces selectItemAtIndex:1];
        NSTextField *size = (NSTextField *)findView(sheet.contentView, [NSTextField class], YES);
        assert([size.stringValue isEqual:@"13"]);
        size.stringValue = @"14.5";
        [(NSButton *)[sheet.defaultButtonCell controlView] performClick:nil];
        assert([response[@"outcome"] isEqual:@"accepted"]);
        assert([response[@"values"][@"face"] isEqual:@"review"]);
        assert([response[@"values"][@"size"] isEqual:@14848]);
        [response release]; response = nil;

        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.3]];
        [presenter presentRequest:font parent:parent completion:complete];
        [presenter cancelRequest:font[@"request_id"]];
        assert([response[@"outcome"] isEqual:@"cancelled"] && !response[@"values"]);
        [response release]; response = nil;

        NSMutableDictionary *missing = [[font mutableCopy] autorelease];
        missing[@"postscript_names"] = @{@"regular":@"DefinitelyAbsentPortholeTestFace",
                                          @"review":@"Helvetica-Bold", @"unknown":@"AlsoAbsentPortholeTestFace"};
        [presenter presentRequest:missing parent:parent completion:complete];
        assert([response[@"outcome"] isEqual:@"unavailable"]);
        assert(!parent.attachedSheet);
        [response release];
        [parent orderOut:nil];
        puts("native_ui_font: OK");
    }
}
