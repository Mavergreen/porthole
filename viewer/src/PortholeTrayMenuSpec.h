// PortholeTrayMenuSpec -- the items an app's manifest adds to its menu-bar menu (top-level
// "trayMenu"), between the viewer's own "Open <app>" and "Quit":
//   {"title": "Lock", "shortcutLabel": "⇧⌘L", "send": "ctrl+shift+l", "enabledWhen": "unlocked"}
//   {"title": "Open Quick Access", "send": "ctrl+shift+space", "popup": true}   its next popup comes forward
//   {"separator": true}
// shortcutLabel is only shown (a global hotkey, declared apart, is what answers it).
#import <Foundation/Foundation.h>

@interface PortholeTrayMenuItem : NSObject
@property (nonatomic, readonly, copy) NSString *title;
@property (nonatomic, readonly, copy) NSString *shortcutLabel;
@property (nonatomic, readonly, copy) NSString *send;
@property (nonatomic, readonly, copy) NSString *enabledWhen;
@property (nonatomic, readonly) BOOL popup;
@property (nonatomic, readonly) BOOL separator;
@end

// The usable items of `manifest`'s "trayMenu", in order; anything malformed is left out.
NSArray *PortholeTrayMenuItemsFromManifest(id manifest);
