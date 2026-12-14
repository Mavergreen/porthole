// The menu-bar menu items an app's manifest declares (top-level "trayMenu").
#import <Foundation/Foundation.h>
#import "PortholeTrayMenuSpec.h"
#include <assert.h>
#include <stdio.h>

static id json(NSString *s) {
    return [NSJSONSerialization JSONObjectWithData:[s dataUsingEncoding:NSUTF8StringEncoding] options:0 error:NULL];
}

static void test_a_tray_menu_parses(void) {
    NSArray *items = PortholeTrayMenuItemsFromManifest(json(@"{\"trayMenu\": ["
        "{\"title\": \"Open Quick Access\", \"shortcutLabel\": \"⇧⌘Space\", \"send\": \"ctrl+shift+space\", \"popup\": true},"
        "{\"separator\": true},"
        "{\"title\": \"Lock\", \"shortcutLabel\": \"⇧⌘L\", \"send\": \"ctrl+shift+l\", \"enabledWhen\": \"unlocked\"},"
        "{\"title\": \"Settings\", \"send\": \"ctrl+comma\"}]}"));
    assert(items.count == 4);
    PortholeTrayMenuItem *qa = items[0], *sep = items[1], *lock = items[2], *settings = items[3];
    assert([qa.title isEqualToString:@"Open Quick Access"] && [qa.shortcutLabel isEqualToString:@"⇧⌘Space"]);
    assert([qa.send isEqualToString:@"ctrl+shift+space"] && qa.popup && !qa.separator);
    assert(sep.separator && sep.title == nil);
    assert([lock.enabledWhen isEqualToString:@"unlocked"] && !lock.popup);
    assert(settings.shortcutLabel == nil && settings.enabledWhen == nil);
    printf("ok test_a_tray_menu_parses\n");
}

static void test_malformed_items_are_dropped(void) {
    NSArray *items = PortholeTrayMenuItemsFromManifest(json(@"{\"trayMenu\": ["
        "{\"send\": \"ctrl+a\"}, {\"title\": \"\", \"send\": \"ctrl+a\"}, {\"title\": \"No action\"},"
        "\"a string\", {\"title\": 7, \"send\": \"ctrl+a\"}, {\"title\": \"Fine\", \"send\": \"ctrl+a\"}]}"));
    assert(items.count == 1);
    PortholeTrayMenuItem *fine = items[0];
    assert([fine.title isEqualToString:@"Fine"]);
    assert(PortholeTrayMenuItemsFromManifest(json(@"{\"trayMenu\": {}}")).count == 0);
    assert(PortholeTrayMenuItemsFromManifest(json(@"{}")).count == 0);
    assert(PortholeTrayMenuItemsFromManifest(nil).count == 0);
    printf("ok test_malformed_items_are_dropped\n");
}

int main(void) {
    @autoreleasepool {
        test_a_tray_menu_parses();
        test_malformed_items_are_dropped();
        printf("test_tray_menu_spec: OK\n");
    }
    return 0;
}
