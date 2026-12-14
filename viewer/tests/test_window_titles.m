#import <Foundation/Foundation.h>
#import "PortholeWindowTitles.h"
#include <assert.h>

int main(void) {
    @autoreleasepool {
        assert([PortholeTitleFromMetadata(@{@"title": @"Lock Screen — 1Password"}) isEqualToString:@"Lock Screen — 1Password"]);
        NSData *utf8 = [@"All Items — 1Password" dataUsingEncoding:NSUTF8StringEncoding];
        assert([PortholeTitleFromMetadata(@{@"title": utf8}) isEqualToString:@"All Items — 1Password"]);
        assert(PortholeTitleFromMetadata(@{@"size-constraints": @{}}) == nil);
        assert(PortholeTitleFromMetadata(@[@"not a dict"]) == nil);

        // An app's states, as its manifest reads them from its windows' titles.
        NSDictionary *states = @{@"locked": @{@"titlePrefix": @"Lock Screen"}};
        assert(PortholeTitlesSayState(@[@"Lock Screen — 1Password"], states, @"locked"));
        assert(PortholeTitlesSayState(@[@"1Password", @"Lock Screen — 1Password"], states, @"locked"));
        assert(!PortholeTitlesSayState(@[@"All Items — 1Password"], states, @"locked"));
        assert(!PortholeTitlesSayState(@[], states, @"locked"));
        assert(!PortholeTitlesSayState(@[@"Lock Screen — 1Password"], nil, @"locked"));      // no states declared
        assert(!PortholeTitlesSayState(@[@"Lock Screen — 1Password"], states, @"muted"));    // not a declared state
        assert(!PortholeTitlesSayState(@[@"Lock Screen"], @{@"locked": @"Lock Screen"}, @"locked"));   // malformed
        assert([PortholeTrackedTitle(NO, nil) isEqualToString:@""]);            // an untitled window is still tracked
        assert([PortholeTrackedTitle(NO, @"Settings") isEqualToString:@"Settings"]);
        assert(PortholeTrackedTitle(YES, @"popup") == nil);                        // popups never are
        // Lock always reads Lock, as on a modern Mac; it grays out only while the app is locked.
        assert(!PortholeEnabledWhen(@"unlocked", @[@"Lock Screen — 1Password"], states));
        assert(PortholeEnabledWhen(@"unlocked", @[@"All Items — 1Password"], states));
        assert(PortholeEnabledWhen(@"unlocked", @[], states));                         // unknown -> offered
        assert(PortholeEnabledWhen(@"unlocked", @[@""], states));
        assert(!PortholeEnabledWhen(@"not:locked", @[@"Lock Screen — X"], states));
        assert(PortholeEnabledWhen(@"locked", @[@"Lock Screen — X"], states));
        assert(!PortholeEnabledWhen(@"locked", @[@"All Items"], states));
        assert(PortholeEnabledWhen(nil, @[@"Lock Screen — X"], states));               // no condition
        assert(PortholeEnabledWhen(@"frobbed", @[@"Lock Screen — X"], states));        // unknown condition
        assert(PortholeWantsDockIcon(YES, 1, NO));
        assert(!PortholeWantsDockIcon(NO, 1, NO));                                     // tray only: menu bar
        assert(PortholeWantsDockIcon(NO, 0, NO));                                      // nothing left: the Dock
        assert(PortholeWantsDockIcon(NO, 1, YES)); // unread keeps the badge visible
        assert(!PortholeQuitsWhenWindowsClose(NO, 0));   // still starting: the launch window closing isn't the end
        assert(PortholeQuitsWhenWindowsClose(YES, 0));   // the app's windows are gone and nothing else holds it
        assert(!PortholeQuitsWhenWindowsClose(YES, 1));  // a menu-bar extra keeps it resident
        // Closing a window on the Mac closes it in the app, as a Linux window manager would -- except
        // the main window, which closes to the menu bar, and popups, which the app dismisses itself.
        // Signal's About, once closed only on the Mac, stayed open in Signal and never came back.
        assert(PortholeCloseTellsApp(NO, NO));     // a dialog: About, Settings, an approval prompt
        assert(!PortholeCloseTellsApp(YES, NO));   // the main window: close to the menu bar
        assert(!PortholeCloseTellsApp(NO, YES));   // a popup
        // A new window: (overrideRedirect, appShownSomething, appActive, launchedAtLogin, userAsked)
        assert(PortholeNewWindowFor(NO, NO, NO, NO, NO) == PortholeWindowActivate);     // the user launched it
        assert(PortholeNewWindowFor(NO, NO, NO, YES, NO) == PortholeWindowStay);        // launched at login
        // A prompt takes focus, even after a launch at login: left behind another app's focused window, a
        // password typed by reflex would land there.
        assert(PortholeNewWindowFor(NO, YES, NO, YES, NO) == PortholeWindowActivate);
        assert(PortholeNewWindowFor(NO, YES, NO, NO, NO) == PortholeWindowActivate);
        assert(PortholeNewWindowFor(YES, YES, NO, NO, NO) == PortholeWindowStay);       // a popup while in back
        assert(PortholeNewWindowFor(NO, YES, YES, NO, NO) == PortholeWindowActivate);   // already in front
        assert(PortholeNewWindowFor(YES, YES, NO, NO, YES) == PortholeWindowActivate);  // the tray was clicked
        // The app resizing its own window: the size xpra says it now has.
        long wid = 0; int w = 0, h = 0;
        assert(PortholeAppResize(@"window-move-resize", @[[NSData data], @7, @10, @20, @400, @310, @0], &wid, &w, &h));
        assert(wid == 7 && w == 400 && h == 310);
        assert(PortholeAppResize(@"window-resized", @[[NSData data], @8, @300, @200, @0], &wid, &w, &h));
        assert(wid == 8 && w == 300 && h == 200);
        assert(PortholeAppResize(@"configure-override-redirect", @[[NSData data], @9, @1, @2, @120, @90], &wid, &w, &h));
        assert(wid == 9 && w == 120 && h == 90);
        assert(!PortholeAppResize(@"window-move-resize", @[[NSData data], @7, @10, @20, @400], &wid, &w, &h));   // short
        assert(!PortholeAppResize(@"window-move-resize", @[[NSData data], @7, @10, @20, @0, @310], &wid, &w, &h)); // no size
        assert(!PortholeAppResize(@"window-metadata", @[[NSData data], @7, @{}], &wid, &w, &h));
        printf("test_window_titles: OK\n");
    }
    return 0;
}
