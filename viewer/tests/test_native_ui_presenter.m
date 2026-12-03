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
        [presenter cancelRequest:form[@"request_id"]];
        assert([outcome isEqual:@"cancelled"]);
        assert(second.attachedSheet == nil);
        assert([[second.contentView subviews] count] == secondViews);
        [outcome release]; outcome = nil;
        [presenter presentRequest:form parent:nil
                       completion:^(NSDictionary *response) { outcome = [response[@"outcome"] copy]; }];
        assert([outcome isEqual:@"unavailable"]);
        [outcome release];
        [first orderOut:nil];
        [second orderOut:nil];
        printf("native_ui_presenter: OK\n");
    }
}
