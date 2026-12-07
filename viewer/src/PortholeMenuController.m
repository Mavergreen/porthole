#import "PortholeMenuController.h"
#import "PortholeMenuModel.h"
#import "PortholeKeyboard.h"

@implementation PortholeMenuController {
    NSMenu *_mainMenu;              // weak (owned by NSApp)
    NSMenuItem *_windowClose;
    NSString *_windowCloseKey;
    NSUInteger _windowCloseModifiers;
    NSMenuItem *_windowHolder;      // weak (lives in _mainMenu)
    id<PortholeMenuProducer> _active;     // weak (owned by the app delegate)
    id<PortholeMenuProducer> _static;    // weak
    id<PortholeMenuProducer> _remote;    // weak
    NSArray *_lastStaticSnapshot;  // to restore on revert
    NSMutableArray *_placedItems;  // items merged into existing Mac menus
    NSMenuItem *_originalAbout;   // retained while remote About owns its position
    NSMenuItem *_replacedEditHolder;
    NSMenu *_originalEdit;
    NSMenu *_guestEdit;
    BOOL _localEditing;
    BOOL _guestCloseShortcutEnabled;
    NSMutableArray *_appHolders;    // NSMenuItem* top-level menus we inserted
    NSMapTable *_itemById;          // nodeId -> NSMenuItem (strong values; flushed by removeAllObjects in rebuildTopLevel before the menu tears items down)
    NSMapTable *_nodeById;          // nodeId -> PortholeMenuNode (for lazy/open)
    NSMenu *_backingPopupMenu;
    NSWindow *_backingPopupOwner;
    BOOL _backingPopupDraining;
    NSArray *_pendingSnapshot;
    NSMapTable *_nodeIdByMenu;      // NSMenu -> nodeId(NSNumber)
}

- (id)initWithMainMenu:(NSMenu *)mainMenu windowHolder:(NSMenuItem *)windowHolder {
    if ((self = [super init])) {
        _mainMenu = mainMenu;
        _windowHolder = windowHolder;
        for (NSMenuItem *item in [_windowHolder.submenu itemArray]) {
            if (item.action == @selector(performClose:) && item.keyEquivalent.length) {
                _windowClose = [item retain];
                _windowCloseKey = [item.keyEquivalent copy];
                _windowCloseModifiers = item.keyEquivalentModifierMask;
                break;
            }
        }
        _placedItems = [[NSMutableArray alloc] init];
        _appHolders = [[NSMutableArray alloc] init];
        _itemById = [[NSMapTable strongToStrongObjectsMapTable] retain];
        _nodeById = [[NSMapTable strongToStrongObjectsMapTable] retain];
        _nodeIdByMenu = [[NSMapTable weakToStrongObjectsMapTable] retain];
    }
    return self;
}

- (void)useProducer:(id<PortholeMenuProducer>)p {
    [self finishBackingPopup];
    _active = p;
    p.delegate = self;
    [p start];
}

- (void)useStaticProducer:(id<PortholeMenuProducer>)staticP remoteProducer:(id<PortholeMenuProducer>)remoteP {
    _static = staticP; _remote = remoteP;
    if (staticP) { staticP.delegate = self; _active = staticP; [staticP start]; }
    if (remoteP) { remoteP.delegate = self; [remoteP start]; }  // upgrades on its snapshot
}

// The producer says which items are enabled; AppKit's autoenabling would re-enable every one
// we target as the menu opens.
- (NSMenu *)appMenuTitled:(NSString *)title {
    NSMenu *m = [[[NSMenu alloc] initWithTitle:(title ?: @"")] autorelease];
    [m setAutoenablesItems:NO];
    [m setDelegate:self];
    return m;
}

- (void)applyShortcutOf:(PortholeMenuNode *)n toItem:(NSMenuItem *)it {
    NSUInteger mods = PortholeLiveMenuModifiers(n.accelKey, n.accelMods, PortholeShortcutBindings());
    NSString *key = mods || !(n.accelMods & NSControlKeyMask) ? n.accelKey : nil;
    [it setKeyEquivalent:(key ?: @"")];
    [it setKeyEquivalentModifierMask:(key.length ? mods : 0)];
}

- (NSMenuItem *)buildItem:(PortholeMenuNode *)n intoMenu:(NSMenu *)menu {
    if ([n.role isEqualToString:@"separator"]) {
        [menu addItem:[NSMenuItem separatorItem]];
        return nil;
    }
    NSMenuItem *it = [menu addItemWithTitle:(n.label ?: @"")
        action:@selector(menuInvoke:) keyEquivalent:@""];
    [self applyShortcutOf:n toItem:it];
    [it setTarget:self];
    if ([n.slot isEqual:@"fullscreen"]) {
        [it setAction:@selector(toggleFullScreen:)];
        [it setTarget:nil];
        [it setKeyEquivalent:@"f"];
        [it setKeyEquivalentModifierMask:NSControlKeyMask | NSCommandKeyMask];
    }
    [it setEnabled:n.enabled];
    [it setHidden:!n.visible];
    if (n.hasChecked) [it setState:(n.checked ? NSOnState : NSOffState)];
    [it setRepresentedObject:@(n.nodeId)];
    [_itemById setObject:it forKey:@(n.nodeId)];
    [_nodeById setObject:n forKey:@(n.nodeId)];
    if ([n.role isEqualToString:@"submenu"]) {
        NSMenu *sub = [self appMenuTitled:n.label];
        [it setSubmenu:sub];
        [_nodeIdByMenu setObject:@(n.nodeId) forKey:sub];
        [it setAction:NULL];   // a submenu holder isn't itself invoked
        for (PortholeMenuNode *c in n.children) [self buildItem:c intoMenu:sub];
        [self addTrackingPlaceholder:sub];
    }
    return it;
}

// AppKit can prefer the Window menu when both it and an app action own Cmd-W.
- (void)updateWindowCloseShortcut {
    if (!_windowClose) return;
    NSString *key = (_guestCloseShortcutEnabled && !_localEditing) ? @"" : _windowCloseKey;
    for (NSMenuItem *item in [_itemById objectEnumerator]) {
        if (item.menu && item.isEnabled && !item.isHidden &&
            item.keyEquivalentModifierMask == _windowCloseModifiers &&
            [item.keyEquivalent isEqualToString:_windowCloseKey]) {
            key = @"";
            break;
        }
    }
    [_windowClose setKeyEquivalent:key];
    [_windowClose setKeyEquivalentModifierMask:_windowCloseModifiers];
}

- (void)rebuildTopLevel:(NSArray *)topLevelNodes {
    for (NSMenuItem *item in _placedItems) [[item menu] removeItem:item];
    [_placedItems removeAllObjects];
    NSMenu *application = [[_mainMenu itemAtIndex:0] submenu];
    if (_originalAbout) {
        [application insertItem:_originalAbout atIndex:0];
        [_originalAbout release]; _originalAbout = nil;
    }
    if (_replacedEditHolder) {
        [_replacedEditHolder setSubmenu:_originalEdit];
        [_originalEdit release];
        _originalEdit = nil;
        [_guestEdit release];
        _guestEdit = nil;
        _replacedEditHolder = nil;
    }
    for (NSMenuItem *h in _appHolders) {
        if ([NSApp helpMenu] == h.submenu) [NSApp setHelpMenu:nil];
        [_mainMenu removeItem:h];
    }
    [_nodeIdByMenu removeAllObjects];
    [_appHolders removeAllObjects];
    [_itemById removeAllObjects];
    [_nodeById removeAllObjects];
    NSInteger insertAt = [_mainMenu indexOfItem:_windowHolder];
    if (insertAt < 0) insertAt = [_mainMenu numberOfItems];
    NSMenuItem *edit = [_mainMenu itemWithTitle:@"Edit"];
    for (PortholeMenuNode *top in topLevelNodes) {
        NSMenu *destination = nil;
        if ([top.slot isEqual:@"edit"]) destination = edit.submenu;
        else if ([top.slot isEqual:@"window"]) destination = _windowHolder.submenu;
        if (destination) {
            NSMenuItem *separator = [NSMenuItem separatorItem];
            [destination addItem:separator];
            [_placedItems addObject:separator];
            for (PortholeMenuNode *child in top.children) {
                [self buildItem:child intoMenu:destination];
                [_placedItems addObject:[destination itemAtIndex:destination.numberOfItems-1]];
            }
            continue;
        }
        BOOL replaceEdit = [top.slot isEqual:@"replace-edit"] && edit && !_replacedEditHolder;
        NSMenuItem *holder = replaceEdit ? edit : [[[NSMenuItem alloc] initWithTitle:(top.label ?: @"")
            action:NULL keyEquivalent:@""] autorelease];   // a submenu holder isn't itself invoked
        if (replaceEdit) {
            _replacedEditHolder = edit;
            _originalEdit = [edit.submenu retain];
        }
        NSMenu *sub = [self appMenuTitled:top.label];
        if (replaceEdit) _guestEdit = [sub retain];
        if (!replaceEdit || !_localEditing) [holder setSubmenu:sub];
        [_nodeIdByMenu setObject:@(top.nodeId) forKey:sub];
        [_itemById setObject:holder forKey:@(top.nodeId)];
        [_nodeById setObject:top forKey:@(top.nodeId)];
        for (PortholeMenuNode *c in top.children) {
            BOOL about = [c.slot isEqual:@"about"];
            BOOL settings = [c.slot isEqual:@"settings"];
            if (application && (about || settings)) {
                if (about && !_originalAbout && application.numberOfItems) {
                    _originalAbout = [[application itemAtIndex:0] retain];
                    [application removeItemAtIndex:0];
                }
                NSMenuItem *placed = [self buildItem:c intoMenu:application];
                if (placed) {
                    [application removeItem:placed];
                    [application insertItem:placed atIndex:about ? 0 : MIN(1,application.numberOfItems)];
                    [_placedItems addObject:placed];
                }
            } else [self buildItem:c intoMenu:sub];
        }
        while ([sub numberOfItems] && [[sub itemAtIndex:sub.numberOfItems-1] isSeparatorItem])
            [sub removeItemAtIndex:sub.numberOfItems-1];
        [self addTrackingPlaceholder:sub];
        if (replaceEdit) continue;
        if ([top.slot isEqual:@"help"]) {
            [_mainMenu addItem:holder];
            [NSApp setHelpMenu:sub];
        } else if ([top.slot isEqual:@"file"] && edit) {
            [_mainMenu insertItem:holder atIndex:[_mainMenu indexOfItem:edit]];
            insertAt++;
        } else [_mainMenu insertItem:holder atIndex:insertAt++];
        [_appHolders addObject:holder];
    }
    [self updateWindowCloseShortcut];
}

- (void)setLocalEditing:(BOOL)localEditing {
    if (_localEditing == localEditing) return;
    _localEditing = localEditing;
    if (_replacedEditHolder) [_replacedEditHolder setSubmenu:localEditing ? _originalEdit : _guestEdit];
    [self updateWindowCloseShortcut];
}

- (void)setGuestCloseShortcutEnabled:(BOOL)enabled {
    _guestCloseShortcutEnabled = enabled;
    [self updateWindowCloseShortcut];
}

- (BOOL)hasCommandShortcut:(NSString *)key modifiers:(NSUInteger)modifiers {
    if (!key.length) return NO;
    NSUInteger mask = NSCommandKeyMask | NSControlKeyMask | NSAlternateKeyMask | NSShiftKeyMask;
    for (NSMenuItem *item in [_itemById objectEnumerator]) {
        if (item.menu && item.keyEquivalent.length && (item.keyEquivalentModifierMask & mask) == (modifiers & mask)
                && [item.keyEquivalent caseInsensitiveCompare:key] == NSOrderedSame) return YES;
    }
    return NO;
}

- (BOOL)validateMenuItem:(NSMenuItem *)item {
    NSNumber *nodeID = [item representedObject];
    PortholeMenuNode *node = [_nodeById objectForKey:nodeID];
    return node && node.enabled && node.visible && [_itemById objectForKey:nodeID] == item;
}

- (void)menuInvoke:(NSMenuItem *)sender {
    NSNumber *nid = [sender representedObject];
    if (nid && [_itemById objectForKey:nid] == sender && [sender isEnabled] && ![sender isHidden] && _active) [_active invokeNode:[nid integerValue]];
}

// --- PortholeMenuProducerDelegate (main thread) ---
- (void)producer:(id<PortholeMenuProducer>)p didSnapshot:(NSArray *)topLevelNodes {
    if (p == _static) { [_lastStaticSnapshot release]; _lastStaticSnapshot = [topLevelNodes copy]; }
    // A remote snapshot always wins and becomes active (the "upgrade").
    if (p == _remote) _active = _remote;
    else if (p != _active) return;   // stale static snapshot while remote is active
    if (_backingPopupMenu) {
        [_pendingSnapshot release];
        _pendingSnapshot = [topLevelNodes copy];
    } else [self rebuildTopLevel:topLevelNodes];
}
- (void)producer:(id<PortholeMenuProducer>)p didDelta:(NSArray *)changes {
    if (p != _active) return;
    for (NSDictionary *ch in changes) {
        if (![ch isKindOfClass:[NSDictionary class]]) continue;
        NSNumber *nid = ch[@"id"];
        if (!nid) continue;
        NSMenuItem *it = [_itemById objectForKey:nid];
        if (!it) continue;   // unknown id -> ignore (spec §6)
        PortholeMenuNode *node = [_nodeById objectForKey:nid];
        if (ch[@"enabled"]) {
            node.enabled = [ch[@"enabled"] boolValue];
            [it setEnabled:node.enabled];
        }
        else if (ch[@"enabled"] == [NSNull null]) {}
        if (ch[@"visible"] != nil) {
            node.visible = [ch[@"visible"] boolValue];
            [it setHidden:!node.visible];
        }
        if (ch[@"label"])   [it setTitle:ch[@"label"]];
        if (ch[@"checked"] != nil)
            [it setState:([ch[@"checked"] boolValue] ? NSOnState : NSOffState)];
    }
    [self updateWindowCloseShortcut];
}
- (NSMenu *)backingPopupRootForMenu:(NSMenu *)menu {
    for (NSMenu *candidate = menu; candidate && candidate != _mainMenu; candidate = [candidate supermenu]) {
        NSNumber *nodeId = [_nodeIdByMenu objectForKey:candidate];
        if (nodeId && [[_nodeById objectForKey:nodeId] backingPopup]) return candidate;
    }
    return nil;
}

- (PortholeMenuNode *)nodeForMenu:(NSMenu *)menu {
    NSNumber *nodeId = [_nodeIdByMenu objectForKey:menu];
    return nodeId ? [_nodeById objectForKey:nodeId] : nil;
}

- (void)addPlaceholderToMenu:(NSMenu *)menu title:(NSString *)title {
    NSMenuItem *placeholder = [menu addItemWithTitle:title action:NULL keyEquivalent:@""];
    [placeholder setEnabled:NO];
}

- (void)addTrackingPlaceholder:(NSMenu *)menu {
    if (menu.numberOfItems) return;
    if ([self backingPopupRootForMenu:menu]) {
        // AppKit needs a row to begin tracking while a lazy guest menu opens.
        [self addPlaceholderToMenu:menu title:@""];
    } else if ([self nodeForMenu:menu].refreshOnOpen) {
        [self addPlaceholderToMenu:menu title:NSLocalizedString(@"Loading…", nil)];
    }
}

- (BOOL)hidesBackingPopupForWindow:(NSWindow *)window fallbackOwner:(NSWindow *)fallbackOwner {
    return (_backingPopupMenu || _backingPopupDraining) &&
        window && window == (_backingPopupOwner ?: fallbackOwner);
}

- (void)menuWillOpen:(NSMenu *)menu {
    NSMenu *root = [self backingPopupRootForMenu:menu];
    PortholeMenuNode *node = [self nodeForMenu:menu];
    if (!node) return;
    if (!root) {
        if (node.refreshOnOpen) [_active openNode:node.nodeId];
        return;
    }
    if (![_active respondsToSelector:@selector(openNode:backingPopupRoot:)]) return;
    if (_backingPopupMenu != root) {
        [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(finishBackingPopupDrain) object:nil];
        [self finishBackingPopupDrain];
        [_backingPopupMenu release];
        _backingPopupMenu = [root retain];
        _backingPopupOwner = [([NSApp keyWindow] ?: [NSApp mainWindow]) retain];
    }
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(finishBackingPopup) object:nil];
    [_active openNode:node.nodeId backingPopupRoot:[[_nodeIdByMenu objectForKey:root] integerValue]];
}

- (void)menuDidClose:(NSMenu *)menu {
    if (menu == _backingPopupMenu)
        // AppKit delivers a selected menu item's action after menuDidClose.
        [self performSelector:@selector(finishBackingPopup) withObject:nil afterDelay:0];
}

- (void)finishBackingPopup {
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:_cmd object:nil];
    if (!_backingPopupMenu) return;
    if ([_active respondsToSelector:@selector(closeBackingPopup)]) [_active closeBackingPopup];
    [_backingPopupMenu release];
    _backingPopupMenu = nil;
    // The menu and Xpra use separate streams. A popup already in flight
    // can arrive from Xpra just after the menu close request leaves this viewer.
    _backingPopupDraining = YES;
    [self performSelector:@selector(finishBackingPopupDrain) withObject:nil afterDelay:0.15];
    if (_pendingSnapshot) {
        NSArray *snapshot = [_pendingSnapshot autorelease];
        _pendingSnapshot = nil;
        [self rebuildTopLevel:snapshot];
    }
}

- (void)finishBackingPopupDrain {
    _backingPopupDraining = NO;
    [_backingPopupOwner release];
    _backingPopupOwner = nil;
}

- (void)menuNeedsUpdate:(NSMenu *)menu {
    if ([self backingPopupRootForMenu:menu]) return;
    PortholeMenuNode *node = [self nodeForMenu:menu];
    if (node.lazy && !node.refreshOnOpen && menu.numberOfItems == 0)
        [_active openNode:node.nodeId];
}

// Follow the rendered menu so items placed in the App menu keep their registrations.
- (void)forgetItemsInMenu:(NSMenu *)menu {
    for (NSMenuItem *item in menu.itemArray) {
        NSMenu *submenu = item.submenu;
        if (submenu) {
            [self forgetItemsInMenu:submenu];
            [_nodeIdByMenu removeObjectForKey:submenu];
        }
        NSNumber *nodeId = item.representedObject;
        if (nodeId && [_itemById objectForKey:nodeId] == item) {
            [_itemById removeObjectForKey:nodeId];
            [_nodeById removeObjectForKey:nodeId];
        }
    }
}

// Whether `menu` holds exactly the items `nodes` describe, in order, by id.
- (BOOL)menu:(NSMenu *)menu matchesNodes:(NSArray *)nodes {
    if ((NSUInteger)menu.numberOfItems != nodes.count) return NO;
    for (NSUInteger i = 0; i < nodes.count; i++) {
        PortholeMenuNode *n = nodes[i];
        NSMenuItem *it = [menu itemAtIndex:(NSInteger)i];
        if ([n.role isEqualToString:@"separator"] ? !it.isSeparatorItem
                : ([_itemById objectForKey:@(n.nodeId)] != it ||
                   [n.role isEqualToString:@"submenu"] != (it.submenu != nil)))
            return NO;
    }
    return YES;
}

- (void)fillMenu:(NSMenu *)menu forNode:(PortholeMenuNode *)node children:(NSArray *)children {
    if ([self menu:menu matchesNodes:children]) {
        // A menu built ahead of opening gets its fresh state in place: AppKit keeps tracking
        // the same items, so the row under the pointer and an open submenu stay put.
        for (NSUInteger i = 0; i < children.count; i++) {
            PortholeMenuNode *n = children[i];
            if ([n.role isEqualToString:@"separator"]) continue;
            NSMenuItem *it = [menu itemAtIndex:(NSInteger)i];
            PortholeMenuNode *old = [_nodeById objectForKey:@(n.nodeId)];
            if ([n.role isEqualToString:@"submenu"] && n.lazy && !n.children.count &&
                    !old.lazy && old.children.count) {
                // Reported before the app built it again; keep what we have.
                n.children = old.children;
                n.lazy = NO;
            }
            n.backingPopup = old.backingPopup;
            n.slot = old.slot;
            [_nodeById setObject:n forKey:@(n.nodeId)];
            if (![it.title isEqualToString:(n.label ?: @"")]) [it setTitle:(n.label ?: @"")];
            if (![n.slot isEqual:@"fullscreen"]) [self applyShortcutOf:n toItem:it];
            [it setEnabled:n.enabled];
            [it setHidden:!n.visible];
            if (n.hasChecked) [it setState:(n.checked ? NSOnState : NSOffState)];
            if (it.submenu && (n.children.count || !n.lazy)) {
                [self fillMenu:it.submenu forNode:n children:n.children];
                [self addTrackingPlaceholder:it.submenu];
            }
        }
    } else {
        [self forgetItemsInMenu:menu];
        [menu removeAllItems];
        for (PortholeMenuNode *child in children) [self buildItem:child intoMenu:menu];
    }
    node.children = [[children mutableCopy] autorelease];
    node.lazy = NO;   // populated; legacy producers wait for another snapshot
    if (node.refreshOnOpen && !menu.numberOfItems)
        [self addPlaceholderToMenu:menu title:NSLocalizedString(@"No Items", nil)];
}

- (void)producer:(id<PortholeMenuProducer>)p didPopulate:(NSInteger)nodeId children:(NSArray *)children {
    if (p != _active) return;
    NSMenuItem *holder = [_itemById objectForKey:@(nodeId)];
    NSMenu *sub = [holder submenu];
    if (!sub) return;
    [self fillMenu:sub forNode:[_nodeById objectForKey:@(nodeId)] children:children];
    [self updateWindowCloseShortcut];
}
- (void)producerDidEnd:(id<PortholeMenuProducer>)p {
    if (p != _remote) return;
    if (_active == _remote) {
        [_pendingSnapshot release];
        _pendingSnapshot = nil;
        [self finishBackingPopup];
        _active = _static;
        if (_lastStaticSnapshot) [self rebuildTopLevel:_lastStaticSnapshot];
        else [self rebuildTopLevel:@[]];
    }
}

// --- test seams ---
- (NSUInteger)appMenuCount { return _appHolders.count; }
- (NSMenuItem *)itemForNodeId:(NSInteger)nodeId { return [_itemById objectForKey:@(nodeId)]; }

- (void)dealloc {
    [NSObject cancelPreviousPerformRequestsWithTarget:self];
    [_backingPopupMenu release]; [_backingPopupOwner release]; [_pendingSnapshot release];
    [_lastStaticSnapshot release];
    [_windowClose release]; [_windowCloseKey release];
    [_placedItems release]; [_originalAbout release];
    [_originalEdit release]; [_guestEdit release];
    [_appHolders release]; [_itemById release]; [_nodeById release]; [_nodeIdByMenu release];
    [super dealloc];
}
@end
