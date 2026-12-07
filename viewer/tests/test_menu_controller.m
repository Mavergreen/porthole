#import <Cocoa/Cocoa.h>
#import "PortholeMenuController.h"
#import "PortholeMenuModel.h"
#include <assert.h>

// A trivial producer the test drives by hand.
@interface FakeProducer : NSObject <PortholeMenuProducer>
@property(assign, nonatomic) id<PortholeMenuProducerDelegate> delegate;
@property(retain) NSArray *snapshot;
@property(assign) NSInteger lastInvoked;
@property(assign) NSInteger lastOpened;
@property(assign) NSUInteger openCount;
@property(assign) NSUInteger invocationCount;
@property(assign) NSInteger popupRoot;
@property(assign) NSUInteger popupCloseCount;
@end
@implementation FakeProducer
- (void)start { [_delegate producer:self didSnapshot:_snapshot]; }
- (void)openNode:(NSInteger)n { _lastOpened = n; _openCount++; }
- (void)invokeNode:(NSInteger)n { _lastInvoked = n; _invocationCount++; }
- (void)openNode:(NSInteger)n backingPopupRoot:(NSInteger)root { _lastOpened = n; _popupRoot = root; }
- (void)closeBackingPopup { _popupCloseCount++; }
- (void)stop {}
- (void)dealloc { [_snapshot release]; [super dealloc]; }
@end

static PortholeMenuNode *mk(NSInteger i, NSString *role, NSString *label) {
    PortholeMenuNode *n = [[[PortholeMenuNode alloc] init] autorelease];
    n.nodeId = i; n.role = role; n.label = label; n.children = [NSMutableArray array];
    return n;
}

int main(void) {
    @autoreleasepool {
        [NSApplication sharedApplication];   // NSMenu needs the app object (not a run loop)
        NSMenu *main = [[[NSMenu alloc] initWithTitle:@""] autorelease];
        [main addItemWithTitle:@"" action:NULL keyEquivalent:@""];       // App
        [main addItemWithTitle:@"Edit" action:NULL keyEquivalent:@""];   // Edit
        NSMenuItem *winHolder = [main addItemWithTitle:@"Window" action:NULL keyEquivalent:@""];

        PortholeMenuController *c = [[[PortholeMenuController alloc]
            initWithMainMenu:main windowHolder:winHolder] autorelease];

        PortholeMenuNode *file = mk(1, @"submenu", @"File");
        PortholeMenuNode *save = mk(2, @"item", @"Save"); save.enabled = YES;
        PortholeMenuNode *reload = mk(3, @"item", @"Reload"); reload.enabled = NO;
        [file.children addObject:save];
        [file.children addObject:reload];

        FakeProducer *fp = [[[FakeProducer alloc] init] autorelease];
        fp.snapshot = @[file];
        [c useProducer:fp];

        assert([c appMenuCount] == 1);
        // Inserted between Edit (index 1) and Window (now index 3).
        NSInteger fileIdx = [main indexOfItemWithTitle:@"File"];
        NSInteger winIdx  = [main indexOfItemWithTitle:@"Window"];
        assert(fileIdx == 2 && winIdx == 3);

        NSMenuItem *saveItem = [c itemForNodeId:2];
        NSMenuItem *reloadItem = [c itemForNodeId:3];
        assert(saveItem && [saveItem isEnabled]);
        assert(reloadItem && ![reloadItem isEnabled]);   // gray-out from the model
        // AppKit re-validates a menu's items as it opens; the model's gray-out must survive that.
        [[reloadItem menu] update];
        assert(![reloadItem isEnabled]);

        // Invoking routes to the producer by nodeId.
        [saveItem.target performSelector:saveItem.action withObject:saveItem];
        assert(fp.lastInvoked == 2);

        // --- delta: flip enabled + checked + label in place, no rebuild ---
        NSMenuItem *fileHolderBefore = [c itemForNodeId:1];
        [c producer:fp didDelta:@[
            @{@"id": @3, @"enabled": @YES},                 // Reload becomes enabled
            @{@"id": @2, @"label": @"Save All"},            // Save relabeled
        ]];
        assert([[c itemForNodeId:3] isEnabled]);
        assert([[[c itemForNodeId:2] title] isEqualToString:@"Save All"]);
        // Same holder object -> no rebuild happened.
        assert([c itemForNodeId:1] == fileHolderBefore);

        [c producer:fp didDelta:@[@{@"id": @2, @"enabled": @NO}]];
        assert(![[c itemForNodeId:2] isEnabled]);   // @NO applied, not skipped

        // --- lazy submenu: opening requests children; didPopulate fills them ---
        PortholeMenuNode *tools = mk(10, @"submenu", @"Tools"); tools.lazy = YES;  // no children yet
        FakeProducer *fp2 = [[[FakeProducer alloc] init] autorelease];
        fp2.snapshot = @[tools];
        __block NSInteger opened = 0;
        [c useProducer:fp2];
        NSMenuItem *toolsHolder = [c itemForNodeId:10];
        assert([[toolsHolder submenu] numberOfItems] == 0);
        // Simulate the delegate callback the OS fires when the menu opens:
        [c menuNeedsUpdate:[toolsHolder submenu]];
        // Producer answers with children:
        PortholeMenuNode *opt = mk(11, @"item", @"Options"); opt.enabled = YES;
        [c producer:fp2 didPopulate:10 children:@[opt]];
        assert([[toolsHolder submenu] numberOfItems] == 1);
        assert([c itemForNodeId:11] != nil);
        (void)opened;

        PortholeMenuNode *view = mk(110, @"submenu", @"View");
        view.backingPopup = YES; view.lazy = YES;
        fp2.snapshot = @[view];
        [c useProducer:fp2];
        NSMenu *viewMenu = [[c itemForNodeId:110] submenu];
        assert(viewMenu.numberOfItems == 1);
        assert([viewMenu itemAtIndex:0].title.length == 0);
        [c menuNeedsUpdate:viewMenu];
        assert(fp2.popupRoot == 0);
        [c menuWillOpen:viewMenu];
        assert(fp2.lastOpened == 110 && fp2.popupRoot == 110);
        PortholeMenuNode *toolbars = mk(111, @"submenu", @"Toolbars"); toolbars.lazy = YES;
        [c producer:fp2 didPopulate:110 children:@[toolbars]];
        NSMenu *toolbarsMenu = [[c itemForNodeId:111] submenu];
        [c menuWillOpen:toolbarsMenu];
        assert(fp2.lastOpened == 111 && fp2.popupRoot == 110);
        [c menuDidClose:toolbarsMenu];
        assert(fp2.popupCloseCount == 0);
        [c menuDidClose:viewMenu];
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.04]];
        assert(fp2.popupCloseCount == 1);
        NSWindow *guest = [[[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 80, 80)
            styleMask:NSTitledWindowMask backing:NSBackingStoreBuffered defer:YES] autorelease];
        NSWindow *another = [[[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 80, 80)
            styleMask:NSTitledWindowMask backing:NSBackingStoreBuffered defer:YES] autorelease];
        // Xpra can deliver the popup after the native menu sends its close request.
        assert([c hidesBackingPopupForWindow:guest fallbackOwner:guest]);
        assert(![c hidesBackingPopupForWindow:another fallbackOwner:guest]);
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.25]];
        assert(![c hidesBackingPopupForWindow:guest fallbackOwner:guest]);

        // Replacing a subtree retires its old items and nested menu registrations.
        PortholeMenuNode *option = mk(112, @"item", @"Toolbar Options");
        [c producer:fp2 didPopulate:111 children:@[option]];
        NSMenuItem *oldOption = [[[c itemForNodeId:112] retain] autorelease];
        assert(oldOption);
        [c producer:fp2 didPopulate:110 children:@[]];
        assert(![c itemForNodeId:111] && ![c itemForNodeId:112]);
        NSUInteger oldInvocations = fp2.invocationCount;
        [oldOption.target performSelector:oldOption.action withObject:oldOption];
        assert(fp2.invocationCount == oldInvocations);

        // A prefilled menu, opened, gets its fresh state in place: AppKit keeps tracking the
        // same items, so the row under the pointer and an open submenu stay put.
        PortholeMenuNode *layout = mk(114, @"submenu", @"Layout"); layout.lazy = YES;
        PortholeMenuNode *zoom = mk(115, @"item", @"Zoom In");
        [c producer:fp2 didPopulate:110 children:@[layout, zoom]];
        NSMenuItem *layoutItem = [c itemForNodeId:114], *zoomItem = [c itemForNodeId:115];
        assert(layoutItem.submenu.numberOfItems == 1);   // still lazy: the tracking placeholder
        PortholeMenuNode *layout2 = mk(114, @"submenu", @"Layout");
        layout2.children = [NSMutableArray arrayWithObject:mk(116, @"item", @"Classic View")];
        PortholeMenuNode *zoom2 = mk(115, @"item", @"Zoom In"); zoom2.enabled = NO;
        zoom2.accelKey = @"+"; zoom2.accelMods = NSCommandKeyMask;
        [c producer:fp2 didPopulate:110 children:@[layout2, zoom2]];
        assert([c itemForNodeId:114] == layoutItem && [c itemForNodeId:115] == zoomItem);
        assert(!zoomItem.isEnabled && [zoomItem.keyEquivalent isEqualToString:@"+"]);
        assert(layoutItem.submenu.numberOfItems == 1 &&
               [[layoutItem.submenu itemAtIndex:0].title isEqualToString:@"Classic View"]);
        NSMenuItem *classic = [c itemForNodeId:116];
        // A later lazy report of a built submenu keeps what it has.
        PortholeMenuNode *layout3 = mk(114, @"submenu", @"Layout"); layout3.lazy = YES;
        [c producer:fp2 didPopulate:110 children:@[layout3, zoom2]];
        assert([c itemForNodeId:116] == classic && layoutItem.submenu.numberOfItems == 1);
        // A changed structure is rebuilt.
        [c producer:fp2 didPopulate:110 children:@[zoom2]];
        assert(![c itemForNodeId:114] && [c itemForNodeId:115] != zoomItem);

        // Refresh tracking is independent of lazy loading and remote popups.
        NSMenu *applicationMenu = [[[NSMenu alloc] initWithTitle:@"App"] autorelease];
        [[main itemAtIndex:0] setSubmenu:applicationMenu];
        NSArray *dynamic = [PortholeMenuNode nodesFromArray:@[
            @{@"id": @120, @"role": @"submenu", @"label": @"Dynamic",
              @"refreshOnOpen": @YES, @"lazy": @YES,
              @"children": @[@{@"id": @123, @"label": @"Preferences…", @"slot": @"settings"}]}
        ]];
        FakeProducer *dynamicProducer = [[[FakeProducer alloc] init] autorelease];
        dynamicProducer.snapshot = dynamic;
        [c useProducer:dynamicProducer];
        NSMenu *dynamicMenu = [[c itemForNodeId:120] submenu];
        NSMenuItem *preferences = [c itemForNodeId:123];
        assert(preferences.menu == applicationMenu);
        assert(dynamicMenu.numberOfItems == 1 && ![dynamicMenu itemAtIndex:0].isEnabled);
        [c menuNeedsUpdate:dynamicMenu];
        assert(dynamicProducer.openCount == 0);
        [c menuWillOpen:dynamicMenu];
        assert(dynamicProducer.lastOpened == 120 && dynamicProducer.openCount == 1);
        assert(dynamicProducer.popupRoot == 0);

        NSArray *dynamicChildren = [PortholeMenuNode nodesFromArray:@[
            @{@"id": @121, @"role": @"submenu", @"label": @"Nested", @"refreshOnOpen": @YES,
              @"children": @[@{@"id": @122, @"label": @"Current Action"}]}
        ]];
        [c producer:dynamicProducer didPopulate:120 children:dynamicChildren];
        assert(dynamicMenu.numberOfItems == 1 && [dynamicMenu itemAtIndex:0] == [c itemForNodeId:121]);
        NSMenu *nestedMenu = [[[c itemForNodeId:121] submenu] retain];
        assert(nestedMenu.numberOfItems == 1);
        [c menuWillOpen:nestedMenu];
        assert(dynamicProducer.lastOpened == 121 && dynamicProducer.openCount == 2);
        [c menuDidClose:nestedMenu];
        [c menuDidClose:dynamicMenu];
        [c menuWillOpen:dynamicMenu];
        assert(dynamicProducer.lastOpened == 120 && dynamicProducer.openCount == 3);
        [c producer:dynamicProducer didPopulate:120 children:@[]];
        assert(dynamicMenu.numberOfItems == 1 && ![dynamicMenu itemAtIndex:0].isEnabled);
        [c menuWillOpen:nestedMenu];
        assert(dynamicProducer.openCount == 3);
        [nestedMenu release];
        [c menuDidClose:dynamicMenu];
        [c menuWillOpen:dynamicMenu];
        assert(dynamicProducer.lastOpened == 120 && dynamicProducer.openCount == 4);
        assert(dynamicProducer.popupCloseCount == 0);
        // The settings item belongs to the App menu and survives refresh of its source menu.
        assert([c itemForNodeId:123] == preferences && preferences.menu == applicationMenu);
        [preferences.target performSelector:preferences.action withObject:preferences];
        assert(dynamicProducer.lastInvoked == 123);

        // AppKit prefers the built-in Window shortcut when two items claim Cmd-W.
        NSMenu *windowMenu = [[[NSMenu alloc] initWithTitle:@"Window"] autorelease];
        NSMenuItem *closeWindow = [windowMenu addItemWithTitle:@"Close" action:@selector(performClose:) keyEquivalent:@"w"];
        [winHolder setSubmenu:windowMenu];
        PortholeMenuController *browser = [[[PortholeMenuController alloc]
            initWithMainMenu:main windowHolder:winHolder] autorelease];
        PortholeMenuNode *browserFile = mk(60, @"submenu", @"File");
        PortholeMenuNode *closeTab = mk(61, @"item", @"Close Tab");
        closeTab.accelKey = @"w";
        closeTab.accelMods = NSCommandKeyMask;
        [browserFile.children addObject:closeTab];
        FakeProducer *browserProducer = [[[FakeProducer alloc] init] autorelease];
        browserProducer.snapshot = @[browserFile];
        [browser useProducer:browserProducer];
        assert([[closeWindow keyEquivalent] length] == 0);
        NSEvent *commandW = [NSEvent keyEventWithType:NSKeyDown location:NSZeroPoint
            modifierFlags:NSCommandKeyMask timestamp:0 windowNumber:0
            context:nil characters:@"w" charactersIgnoringModifiers:@"w" isARepeat:NO keyCode:13];
        assert([main performKeyEquivalent:commandW]);
        assert(browserProducer.lastInvoked == 61);
        [browser producer:browserProducer didDelta:@[@{@"id": @61, @"enabled": @NO}]];
        assert([[closeWindow keyEquivalent] isEqualToString:@"w"]);
        assert([browser hasCommandShortcut:@"w" modifiers:NSCommandKeyMask]);
        assert(![browser hasCommandShortcut:@"w" modifiers:NSCommandKeyMask | NSShiftKeyMask]);
        [browser producer:browserProducer didDelta:@[@{@"id": @61, @"enabled": @YES}]];
        assert([[closeWindow keyEquivalent] length] == 0);
        [browser producer:browserProducer didSnapshot:@[]];
        assert([[closeWindow keyEquivalent] isEqualToString:@"w"]);

        // A preset can own Cmd-W even when the guest exports no Close Tab item.
        [browser setGuestCloseShortcutEnabled:YES];
        assert(closeWindow.keyEquivalent.length == 0);
        assert(![main performKeyEquivalent:commandW]);
        [browser setLocalEditing:YES];
        assert([closeWindow.keyEquivalent isEqualToString:@"w"]);
        [browser setLocalEditing:NO];
        assert(closeWindow.keyEquivalent.length == 0);

        // --- fallback: static shows first; remote upgrades; remote end reverts ---
        NSMenu *main2 = [[[NSMenu alloc] initWithTitle:@""] autorelease];
        [main2 addItemWithTitle:@"" action:NULL keyEquivalent:@""];
        [main2 addItemWithTitle:@"Edit" action:NULL keyEquivalent:@""];
        NSMenuItem *win2 = [main2 addItemWithTitle:@"Window" action:NULL keyEquivalent:@""];
        PortholeMenuController *c2 = [[[PortholeMenuController alloc]
            initWithMainMenu:main2 windowHolder:win2] autorelease];

        FakeProducer *staticP = [[[FakeProducer alloc] init] autorelease];
        staticP.snapshot = @[mk(1, @"submenu", @"StaticMenu")];
        FakeProducer *remoteP = [[[FakeProducer alloc] init] autorelease];
        PortholeMenuNode *liveMenu = mk(1, @"submenu", @"LiveMenu");
        PortholeMenuNode *liveGo = mk(2, @"item", @"Go"); liveGo.enabled = YES;
        [liveMenu.children addObject:liveGo];
        remoteP.snapshot = @[liveMenu];

        [c2 useStaticProducer:staticP remoteProducer:remoteP];
        // Both were started; remote's snapshot wins -> LiveMenu shown.
        assert([main2 indexOfItemWithTitle:@"LiveMenu"] >= 0);
        assert([main2 indexOfItemWithTitle:@"StaticMenu"] < 0);
        // Invoke a leaf routes to the remote (active) producer.
        NSMenuItem *go = [c2 itemForNodeId:2];
        [go.target performSelector:go.action withObject:go];
        assert(remoteP.lastInvoked == 2);
        // Remote ends -> revert to static.
        [c2 producerDidEnd:remoteP];
        assert([main2 indexOfItemWithTitle:@"StaticMenu"] >= 0);
        assert([main2 indexOfItemWithTitle:@"LiveMenu"] < 0);

        // A remote native placement merges into the App and Edit menus, with Help last.
        NSMenu *app = [[[NSMenu alloc] initWithTitle:@"App"] autorelease];
        [[main2 itemAtIndex:0] setSubmenu:app];
        NSMenuItem *fallback = [app addItemWithTitle:@"Generic About" action:NULL keyEquivalent:@""];
        NSMenu *edit = [[[NSMenu alloc] initWithTitle:@"Edit"] autorelease];
        [[main2 itemWithTitle:@"Edit"] setSubmenu:edit];
        [edit addItemWithTitle:@"Copy" action:NULL keyEquivalent:@"c"];
        PortholeMenuNode *help = mk(20, @"submenu", @"Help"); help.slot = @"help";
        PortholeMenuNode *about = mk(21, @"item", @"About Signal"); about.slot = @"about";
        PortholeMenuNode *guide = mk(22, @"item", @"User Guide");
        [help.children addObjectsFromArray:@[guide, about]];
        PortholeMenuNode *remoteEdit = mk(23, @"submenu", @"Bearbeiten"); remoteEdit.slot = @"edit";
        [remoteEdit.children addObject:mk(24, @"item", @"Paste and Match Style")];
        [c2 producer:remoteP didSnapshot:@[remoteEdit,help]];
        assert([main2 itemAtIndex:main2.numberOfItems-1].submenu == [NSApp helpMenu]);
        assert([main2 indexOfItemWithTitle:@"Bearbeiten"] < 0 && edit.numberOfItems == 3);
        NSMenuItem *realAbout = [[[c2 itemForNodeId:21] retain] autorelease];
        assert([app itemAtIndex:0] == realAbout);
        [realAbout.target performSelector:realAbout.action withObject:realAbout];
        assert(remoteP.lastInvoked == 21);
        [c2 producerDidEnd:remoteP];
        assert([app itemAtIndex:0] == fallback && edit.numberOfItems == 1);
        [c2 producer:remoteP didSnapshot:@[remoteEdit,help]];
        remoteP.lastInvoked = 0;
        [realAbout.target performSelector:realAbout.action withObject:realAbout];
        assert(remoteP.lastInvoked == 0);
        [c2 producerDidEnd:remoteP];

        NSMenuItem *nativeEdit = [main2 itemWithTitle:@"Edit"];
        PortholeMenuNode *liveEdit = mk(30, @"submenu", @"Bearbeiten");
        liveEdit.slot = @"replace-edit";
        liveEdit.lazy = YES;
        [c2 producer:remoteP didSnapshot:@[liveEdit]];
        assert([c2 itemForNodeId:30] == nativeEdit);
        assert(nativeEdit.submenu != edit && [main2 indexOfItemWithTitle:@"Bearbeiten"] < 0);
        [c2 menuNeedsUpdate:nativeEdit.submenu];
        assert(remoteP.lastOpened == 30);
        PortholeMenuNode *undo = mk(31, @"item", @"Undo");
        undo.enabled = NO;
        undo.accelKey = @"z";
        undo.accelMods = NSCommandKeyMask;
        [c2 producer:remoteP didPopulate:30 children:@[undo]];
        NSMenuItem *undoItem = [c2 itemForNodeId:31];
        assert(undoItem.menu == nativeEdit.submenu && ![undoItem isEnabled]);
        NSEvent *cmdZ = [NSEvent keyEventWithType:NSKeyDown location:NSZeroPoint
            modifierFlags:NSCommandKeyMask timestamp:0 windowNumber:0 context:nil
            characters:@"z" charactersIgnoringModifiers:@"z" isARepeat:NO keyCode:6];
        NSUInteger before = remoteP.invocationCount;
        [nativeEdit.submenu performKeyEquivalent:cmdZ];
        assert(remoteP.invocationCount == before);
        [c2 producer:remoteP didDelta:@[@{@"id": @31, @"enabled": @YES}]];
        assert([nativeEdit.submenu performKeyEquivalent:cmdZ]);
        assert(remoteP.lastInvoked == 31 && remoteP.invocationCount == before + 1);
        [c2 setLocalEditing:YES];
        assert(nativeEdit.submenu == edit);
        [nativeEdit.submenu performKeyEquivalent:cmdZ];
        assert(remoteP.invocationCount == before + 1);
        [c2 producer:remoteP didDelta:@[@{@"id": @31, @"enabled": @NO}]];
        [c2 setLocalEditing:NO];
        assert(nativeEdit.submenu == undoItem.menu);
        assert(![undoItem isEnabled]);
        [c2 producerDidEnd:remoteP];
        assert(nativeEdit.submenu == edit && edit.numberOfItems == 1);

        printf("test_menu_controller: OK\n");
    }
    return 0;
}
