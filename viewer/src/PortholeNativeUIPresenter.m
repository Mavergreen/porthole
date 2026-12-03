#import "PortholeNativeUIPresenter.h"
#import "PortholeNativeUIRequest.h"
#include <math.h>

@interface PortholeNativeUIDimmer : NSView
@end
@implementation PortholeNativeUIDimmer
- (void)drawRect:(NSRect)rect {
    [[NSColor colorWithCalibratedWhite:0 alpha:0.22] setFill];
    NSRectFillUsingOperation(rect, NSCompositeSourceOver);
}
@end

static NSDictionary *outcome(NSString *name) {
    return @{@"outcome":name};
}

static BOOL enabled(NSDictionary *item) {
    return !item[@"enabled"] || [item[@"enabled"] boolValue];
}

static NSFont *exactFont(NSString *postScript, CGFloat size) {
    NSFont *font = [NSFont fontWithName:postScript size:size];
    return [font.fontName isEqualToString:postScript] ? font : nil;
}

/* Resolve the intersection before presentation. A private sheet keeps the offered
   menu and selection scoped to the requester, without the shared font manager. */
static NSDictionary *fontRequestForHost(NSDictionary *request) {
    NSDictionary *face = request[@"fields"][0];
    NSDictionary *offered = request[@"postscript_names"];
    NSMutableDictionary *names = [NSMutableDictionary dictionary];
    NSMutableArray *options = [NSMutableArray array];
    for (NSDictionary *option in face[@"options"]) {
        NSString *key = option[@"id"];
        NSString *name = offered[key];
        if (exactFont(name, 13)) {
            names[key] = name;
            [options addObject:option];
        }
    }
    if (!names[face[@"initial"]]) return nil;
    NSMutableDictionary *local = [[request mutableCopy] autorelease];
    NSMutableDictionary *localFace = [[face mutableCopy] autorelease];
    localFace[@"options"] = options;
    local[@"fields"] = @[localFace, request[@"fields"][1]];
    local[@"postscript_names"] = names;
    return local;
}

static NSTextField *label(NSString *text, NSRect frame) {
    NSTextField *view = [[[NSTextField alloc] initWithFrame:frame] autorelease];
    view.stringValue = text;
    view.editable = NO;
    view.selectable = NO;
    view.bordered = NO;
    view.drawsBackground = NO;
    return view;
}

static void fillPopup(NSPopUpButton *popup, NSArray *choices, NSString *selection, NSInteger preferred) {
    NSMenu *menu = [[[NSMenu alloc] initWithTitle:@""] autorelease];
    menu.autoenablesItems = NO;
    NSMenuItem *selected = nil, *first = nil;
    for (NSDictionary *choice in choices) {
        NSMenuItem *item = [[[NSMenuItem alloc] initWithTitle:choice[@"label"] action:NULL keyEquivalent:@""] autorelease];
        item.representedObject = choice[@"id"];
        item.enabled = enabled(choice);
        if ([item isEnabled]) {
            if (!first) first = item;
            if ([choice[@"id"] isEqual:selection]) selected = item;
        }
        [menu addItem:item];
    }
    popup.menu = menu;
    if (!selected && preferred >= 0 && menu.numberOfItems) {
        NSMenuItem *nearby = [menu itemAtIndex:MIN(preferred, menu.numberOfItems - 1)];
        if ([nearby isEnabled]) selected = nearby;
    }
    [popup selectItem:selected ?: first];
    popup.enabled = first != nil;
}

@protocol PortholeNativeUIPanelDelegate <NSWindowDelegate>
- (BOOL)handleEscape;
@end

@interface PortholeNativeUIPanel : NSPanel
@end

@implementation PortholeNativeUIPanel
- (BOOL)performKeyEquivalent:(NSEvent *)event {
    if ([event.charactersIgnoringModifiers isEqual:@"\033"] &&
        [(id<PortholeNativeUIPanelDelegate>)self.delegate handleEscape]) return YES;
    return [super performKeyEquivalent:event];
}
@end

@interface PortholeNativeUIPresentation : NSObject <PortholeNativeUIPanelDelegate, NSMenuDelegate>
@property(nonatomic, readonly) NSWindow *parent;
@property(nonatomic, readonly) BOOL applicationModal;
@property(nonatomic, readonly) BOOL usesColorPanel;
- (instancetype)initWithRequest:(NSDictionary *)request parent:(NSWindow *)parent
                      presented:(void (^)(void))presented completion:(PortholeNativeUICompletion)completion;
- (void)start;
- (void)cancel;
@end

@implementation PortholeNativeUIPresentation {
    NSDictionary *_request;
    NSWindow *_parent;
    NSPanel *_panel;
    NSMenu *_menu;
    NSView *_dimmer;
    NSMutableDictionary *_controls;
    NSMutableDictionary *_values;
    void (^_presented)(void);
    PortholeNativeUICompletion _completion;
    NSString *_popupAction;
    BOOL _runningModal;
    NSColor *_originalColor;
    NSView *_originalAccessory;
    NSString *_originalColorTitle;
    NSButtonCell *_originalDefault;
    id<NSWindowDelegate> _originalColorDelegate;
    BOOL _originalAlpha;
}

- (instancetype)initWithRequest:(NSDictionary *)request parent:(NSWindow *)parent
                      presented:(void (^)(void))presented completion:(PortholeNativeUICompletion)completion {
    if ((self = [super init])) {
        _request = [request copy];
        _parent = [parent retain];
        _controls = [NSMutableDictionary new];
        _values = [NSMutableDictionary new];
        _presented = [presented copy];
        _completion = [completion copy];
        for (NSDictionary *field in request[@"fields"]) {
            if (field[@"initial"]) _values[field[@"id"]] = field[@"initial"];
        }
    }
    return self;
}

- (NSWindow *)parent { return _parent; }
- (BOOL)applicationModal { return [_request[@"scope"] isEqual:@"application"]; }
- (BOOL)usesColorPanel { return [_request[@"kind"] isEqual:@"color"]; }

- (void)reportPresented {
    void (^callback)(void) = [_presented autorelease];
    _presented = nil;
    if (callback) callback();
}

- (void)start {
    if (_parent) [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(ownerClosing:)
        name:NSWindowWillCloseNotification object:_parent];
    if ([_request[@"kind"] isEqual:@"popup"]) {
        [self performSelector:@selector(showPopup) withObject:nil afterDelay:0];
        return;
    }
    if (self.usesColorPanel) [self buildColorPanel];
    else [self buildPanel];
    if (self.applicationModal) {
        [self performSelector:@selector(showApplicationPanel) withObject:nil afterDelay:0];
        return;
    }
    NSView *owner = _parent.contentView;
    _dimmer = [[PortholeNativeUIDimmer alloc] initWithFrame:owner.bounds];
    _dimmer.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    [owner addSubview:_dimmer positioned:NSWindowAbove relativeTo:nil];
    [_parent beginSheet:_panel completionHandler:^(NSModalResponse response) {
        [self cancel];
    }];
    [self reportPresented];
}

- (void)ownerClosing:(NSNotification *)note { [self cancel]; }

- (void)showApplicationPanel {
    if (!_completion) return;
    [self retain];
    _runningModal = YES;
    [_panel center];
    [_panel makeKeyAndOrderFront:nil];
    [self reportPresented];
    if (_completion) [NSApp runModalForWindow:_panel];
    _runningModal = NO;
    [self cancel];
    [self release];
}

- (void)showPopup {
    if (!_completion) return;
    [self retain];
    _menu = [[NSMenu alloc] initWithTitle:_request[@"title"]];
    _menu.delegate = self;
    _menu.autoenablesItems = NO;
    for (NSDictionary *action in _request[@"actions"]) {
        NSMenuItem *item = [[[NSMenuItem alloc] initWithTitle:action[@"label"] action:@selector(popupInvoked:)
                                              keyEquivalent:@""] autorelease];
        item.target = self;
        item.representedObject = action;
        item.enabled = enabled(action);
        item.state = [action[@"checked"] boolValue] ? NSOnState : NSOffState;
        [_menu addItem:item];
    }
    NSDictionary *anchor = _request[@"anchor"];
    NSView *view = _parent.contentView;
    // Coordinates supplied by the backend are points from the top left of the content view.
    NSPoint point = anchor ? NSMakePoint([anchor[@"x"] doubleValue],
        view.isFlipped ? [anchor[@"y"] doubleValue] : NSHeight(view.bounds) - [anchor[@"y"] doubleValue])
        : [view convertPoint:[_parent mouseLocationOutsideOfEventStream] fromView:nil];
    [_menu popUpMenuPositioningItem:nil atLocation:point inView:view];
    if (_popupAction) [self submit:_popupAction];
    else [self cancel];
    [self release];
}

- (void)menuWillOpen:(NSMenu *)menu { [self reportPresented]; }
- (void)popupInvoked:(NSMenuItem *)item {
    NSDictionary *action = item.representedObject;
    if (enabled(action) && ![action[@"cancel"] boolValue]) {
        [_popupAction release];
        _popupAction = [action[@"id"] copy];
    }
}

- (CGFloat)heightForField:(NSDictionary *)field {
    if ([field[@"type"] isEqual:@"multi_choice"]) return 26 + 24 * [field[@"options"] count];
    return 30;
}

- (NSControl *)addField:(NSDictionary *)field toView:(NSView *)view top:(CGFloat)top {
    NSString *type = field[@"type"], *identifier = field[@"id"];
    if ([type isEqual:@"label"]) {
        [view addSubview:label(field[@"label"], NSMakeRect(0, top-26, 410, 22))];
        return nil;
    }
    NSTextField *caption = label(field[@"label"], NSMakeRect(0, top-26, 145, 22));
    [view addSubview:caption];
    NSMutableArray *controls = [NSMutableArray array];
    NSRect frame = NSMakeRect(148, top-27, 245, 26);
    NSControl *first = nil;
    if ([type isEqual:@"bool"] || [type isEqual:@"multi_choice"]) {
        BOOL multiple = [type isEqual:@"multi_choice"];
        NSArray *items = multiple ? field[@"options"] : @[field];
        for (NSDictionary *item in items) {
            NSButton *check = [[[NSButton alloc] initWithFrame:frame] autorelease];
            [check setButtonType:NSSwitchButton];
            check.title = multiple ? item[@"label"] : @"";
            check.enabled = enabled(item);
            BOOL checked = multiple ? [field[@"initial"] containsObject:item[@"id"]] : [field[@"initial"] boolValue];
            check.state = checked ? NSOnState : NSOffState;
            [view addSubview:check];
            [controls addObject:check];
            frame.origin.y -= 24;
        }
        first = controls.firstObject;
    } else if ([type isEqual:@"choice"]) {
        NSPopUpButton *popup = [[[NSPopUpButton alloc] initWithFrame:frame pullsDown:NO] autorelease];
        fillPopup(popup, PortholeNativeUIOptions(field, _values), _values[identifier], -1);
        if ([_request[@"kind"] isEqual:@"font"]) {
            for (NSMenuItem *item in popup.itemArray) {
                NSFont *sample = exactFont(_request[@"postscript_names"][item.representedObject], 13);
                if (sample) item.attributedTitle = [[[NSAttributedString alloc] initWithString:item.title
                    attributes:@{NSFontAttributeName:sample}] autorelease];
            }
        }
        popup.target = self;
        popup.action = @selector(choicesChanged:);
        [view addSubview:popup];
        [controls addObject:popup];
        first = popup;
    } else {
        frame.origin.y += 3;
        frame.size.height = 21;
        NSTextField *input = [[[NSTextField alloc] initWithFrame:frame] autorelease];
        if ([_request[@"kind"] isEqual:@"font"])
            input.stringValue = [@([field[@"initial"] doubleValue] / 1024.0) description];
        else input.stringValue = [field[@"initial"] description];
        [view addSubview:input];
        [controls addObject:input];
        first = input;
    }
    _controls[identifier] = controls;
    for (NSControl *control in controls)
        [control accessibilitySetOverrideValue:field[@"label"] forAttribute:NSAccessibilityDescriptionAttribute];
    return first;
}

- (void)buildPanel {
    CGFloat fieldHeight = 0;
    for (NSDictionary *field in _request[@"fields"]) fieldHeight += [self heightForField:field];
    NSArray *actions = _request[@"actions"];
    CGFloat controlsHeight = MIN(360, fieldHeight);
    CGFloat headingHeight = [_request[@"message"] length] ? 72 : 32;
    CGFloat buttonHeight = 36 * ((actions.count + 2) / 3);
    CGFloat height = 22 + headingHeight + controlsHeight + buttonHeight;
    _panel = [[PortholeNativeUIPanel alloc] initWithContentRect:NSMakeRect(0, 0, 460, height)
                   styleMask:NSTitledWindowMask backing:NSBackingStoreBuffered defer:NO];
    _panel.releasedWhenClosed = NO;
    _panel.title = _request[@"title"];
    _panel.delegate = self;

    NSView *content = _panel.contentView;
    if ([_request[@"message"] length]) {
        NSTextField *message = label(_request[@"message"], NSMakeRect(24, height-68, 412, 56));
        [(NSCell *)message.cell setWraps:YES];
        [content addSubview:message];
    }
    NSMutableArray *keyViews = [NSMutableArray array];
    if (fieldHeight > 0) {
        NSScrollView *scroll = [[[NSScrollView alloc] initWithFrame:NSMakeRect(24, 12 + buttonHeight, 414, controlsHeight)] autorelease];
        scroll.hasVerticalScroller = fieldHeight > controlsHeight;
        NSView *body = [[[NSView alloc] initWithFrame:NSMakeRect(0, 0, 398, fieldHeight)] autorelease];
        CGFloat top = fieldHeight;
        for (NSDictionary *field in _request[@"fields"]) {
            [self addField:field toView:body top:top];
            if (_controls[field[@"id"]]) [keyViews addObjectsFromArray:_controls[field[@"id"]]];
            top -= [self heightForField:field];
        }
        scroll.documentView = body;
        [scroll.contentView scrollToPoint:NSMakePoint(0, MAX(0, fieldHeight-controlsHeight))];
        [content addSubview:scroll];
    }
    [self addButtonsToView:content keyViews:keyViews];
}

- (void)buildColorPanel {
    NSColorPanel *panel = [NSColorPanel sharedColorPanel];
    _panel = [panel retain];
    _originalAccessory = [panel.accessoryView retain];
    _originalColor = [panel.color retain];
    _originalColorTitle = [panel.title copy];
    _originalDefault = [panel.defaultButtonCell retain];
    _originalColorDelegate = [panel.delegate retain];
    _originalAlpha = panel.showsAlpha;
    NSDictionary *field = [_request[@"fields"] firstObject];
    NSArray *rgba = field[@"initial"];
    panel.title = _request[@"title"];
    panel.delegate = self;
    panel.showsAlpha = [field[@"alpha"] boolValue];
    [panel setColor:[NSColor colorWithSRGBRed:[rgba[0] doubleValue] / 65535.0
                                      green:[rgba[1] doubleValue] / 65535.0
                                       blue:[rgba[2] doubleValue] / 65535.0
                                      alpha:[rgba[3] doubleValue] / 65535.0]];
    NSUInteger actionCount = [_request[@"actions"] count];
    CGFloat width = 32 + 137 * MIN(actionCount, 3);
    CGFloat height = 36 * ((actionCount + 2) / 3) + 8;
    NSView *accessory = [[[NSView alloc] initWithFrame:NSMakeRect(0, 0, width, height)] autorelease];
    panel.accessoryView = accessory;
    [self addButtonsToView:accessory keyViews:[NSMutableArray array]];
}

- (void)addButtonsToView:(NSView *)content keyViews:(NSMutableArray *)keyViews {
    NSArray *actions = _request[@"actions"];
    for (NSUInteger i = 0; i < actions.count; ++i) {
        NSDictionary *action = actions[i];
        CGFloat x = NSWidth(content.bounds) - 163 - (i % 3) * 137;
        CGFloat y = 10 + (i / 3) * 36;
        NSButton *button = [[[NSButton alloc] initWithFrame:NSMakeRect(x, y, 134, 30)] autorelease];
        [button setBezelStyle:NSRoundedBezelStyle];
        button.title = action[@"label"];
        button.enabled = enabled(action);
        button.target = self;
        button.action = @selector(buttonInvoked:);
        button.tag = i;
        if ([action[@"cancel"] boolValue]) button.keyEquivalent = @"\033";
        if ([action[@"default"] boolValue]) {
            button.keyEquivalent = @"\r";
            [_panel setDefaultButtonCell:button.cell];
        }
        [content addSubview:button];
        [keyViews addObject:button];
    }
    for (NSUInteger i = 0; i < keyViews.count; ++i)
        [keyViews[i] setNextKeyView:keyViews[(i + 1) % keyViews.count]];
    _panel.initialFirstResponder = keyViews.firstObject;
}

- (void)choicesChanged:(NSPopUpButton *)sender {
    NSString *changed = nil;
    for (NSString *key in _controls)
        if ([_controls[key] firstObject] == sender) { changed = key; break; }
    if (!changed) return;
    NSMutableArray *updates = [NSMutableArray arrayWithObject:changed];
    for (NSUInteger i = 0; i < updates.count; ++i) {
        NSString *key = updates[i];
        NSPopUpButton *current = [_controls[key] firstObject];
        if (current.selectedItem) _values[key] = current.selectedItem.representedObject;
        else [_values removeObjectForKey:key];
        for (NSDictionary *field in _request[@"fields"]) {
            if (![field[@"depends_on"] isEqual:key]) continue;
            NSString *child = field[@"id"];
            NSPopUpButton *popup = [_controls[child] firstObject];
            BOOL index = [field[@"invalidation"] isEqual:@"preserve_index"];
            NSArray *options = _values[key] ? PortholeNativeUIOptions(field, _values) : @[];
            fillPopup(popup, options, index ? nil : _values[child], index ? popup.indexOfSelectedItem : -1);
            [updates addObject:child];
        }
    }
}

- (void)buttonInvoked:(NSButton *)button {
    NSDictionary *action = _request[@"actions"][button.tag];
    if ([action[@"cancel"] boolValue]) [self cancel];
    else [self submit:action[@"id"]];
}

- (void)submit:(NSString *)actionID {
    if (!_completion) return;
    NSMutableDictionary *values = [NSMutableDictionary dictionary];
    for (NSDictionary *field in _request[@"fields"]) {
        NSString *type = field[@"type"], *identifier = field[@"id"];
        if ([type isEqual:@"label"]) continue;
        NSArray *controls = _controls[identifier];
        id control = controls.firstObject, value = nil;
        if ([type isEqual:@"color"]) {
            NSColor *color = [[(NSColorPanel *)_panel color] colorUsingColorSpace:[NSColorSpace sRGBColorSpace]];
            if (color) value = @[@(lround(color.redComponent * 65535.0)),
                                 @(lround(color.greenComponent * 65535.0)),
                                 @(lround(color.blueComponent * 65535.0)),
                                 @([field[@"alpha"] boolValue] ? lround(color.alphaComponent * 65535.0) : 65535)];
        } else if ([type isEqual:@"bool"]) value = [control state] == NSOnState ? @YES : @NO;
        else if ([type isEqual:@"choice"]) value = [[control selectedItem] representedObject];
        else if ([type isEqual:@"multi_choice"]) {
            NSMutableArray *selected = [NSMutableArray array];
            for (NSUInteger i = 0; i < controls.count; ++i)
                if ([controls[i] state] == NSOnState) [selected addObject:field[@"options"][i][@"id"]];
            value = selected;
        } else if ([type isEqual:@"text"]) value = [control stringValue];
        else if ([type isEqual:@"integer"]) {
            NSScanner *scanner = [NSScanner scannerWithString:[control stringValue]];
            if ([_request[@"kind"] isEqual:@"font"]) {
                double points;
                if ([scanner scanDouble:&points] && scanner.isAtEnd &&
                    isfinite(points) && points >= 1.0 && points <= 512.0)
                    value = @(llround(points * 1024.0));
            } else {
                long long number;
                if ([scanner scanLongLong:&number] && scanner.isAtEnd) value = @(number);
            }
        }
        if (value) values[identifier] = value;
    }
    if (!PortholeValidateNativeUIValues(_request, actionID, values) ||
        ([_request[@"kind"] isEqual:@"font"] &&
         !exactFont(_request[@"postscript_names"][values[@"face"]], [values[@"size"] doubleValue] / 1024.0))) {
        NSBeep();
        return;
    }
    NSDictionary *response = @{@"outcome":@"accepted", @"request_id":_request[@"request_id"],
                               @"action_id":actionID, @"values":values};
    NSData *encoded = [NSJSONSerialization dataWithJSONObject:response options:0 error:NULL];
    if (!encoded || encoded.length > 262144) {
        NSBeep();
        return;
    }
    [self finish:response];
}

- (void)cancel { [self finish:outcome(@"cancelled")]; }

- (BOOL)handleEscape {
    NSString *action = _request[@"escape_action"];
    if (!action) return NO;
    [self submit:action];
    return YES;
}

- (BOOL)windowShouldClose:(id)sender {
    if (![self handleEscape]) [self cancel];
    return NO;
}

- (void)finish:(NSDictionary *)response {
    if (!_completion) return;
    [self retain];
    PortholeNativeUICompletion completion = _completion;
    _completion = nil;
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    [NSObject cancelPreviousPerformRequestsWithTarget:self];
    [_menu cancelTracking];
    [_dimmer removeFromSuperview];
    if (_panel.sheetParent) [_panel.sheetParent endSheet:_panel];
    if (_runningModal) [NSApp stopModal];
    [_panel orderOut:nil];
    if (self.usesColorPanel && _panel) {
        NSColorPanel *panel = (NSColorPanel *)_panel;
        panel.delegate = _originalColorDelegate;
        panel.title = _originalColorTitle;
        panel.accessoryView = _originalAccessory;
        panel.showsAlpha = _originalAlpha;
        panel.defaultButtonCell = _originalDefault;
        [panel setColor:_originalColor];
        [_panel release];
        _panel = nil;
    }
    completion(response);
    [completion release];
    [self release];
}

- (void)dealloc {
    _panel.delegate = nil;
    _menu.delegate = nil;
    [_popupAction release];
    [_dimmer release];
    [_panel release];
    [_menu release];
    [_request release];
    [_parent release];
    [_controls release];
    [_values release];
    [_presented release];
    [_completion release];
    [_originalColor release];
    [_originalAccessory release];
    [_originalColorTitle release];
    [_originalDefault release];
    [_originalColorDelegate release];
    [super dealloc];
}
@end

@implementation PortholeNativeUIPresenter {
    NSMutableDictionary *_active;
}

- (instancetype)init {
    if ((self = [super init])) _active = [NSMutableDictionary new];
    return self;
}

- (void)presentRequest:(NSDictionary *)request parent:(NSWindow *)parent
            completion:(PortholeNativeUICompletion)completion {
    [self presentRequest:request parent:parent presented:nil completion:completion];
}

- (void)presentRequest:(NSDictionary *)request parent:(NSWindow *)parent
             presented:(void (^)(void))presented completion:(PortholeNativeUICompletion)completion {
    if (!PortholeValidateNativeUIRequest(request) ||
        ([request[@"scope"] isEqual:@"window"] && !parent)) {
        completion(outcome(@"unavailable"));
        return;
    }
    NSString *token = request[@"request_id"];
    BOOL application = [request[@"scope"] isEqual:@"application"];
    if (_active[token]) {
        completion(outcome(@"cancelled"));
        return;
    }
    if (parent.attachedSheet || [self blocksParent:parent applicationModal:application]) {
        completion(outcome(@"cancelled"));
        return;
    }
    if ([request[@"kind"] isEqual:@"color"]) {
        for (PortholeNativeUIPresentation *active in [_active allValues]) {
            if (active.usesColorPanel) {
                completion(outcome(@"cancelled"));
                return;
            }
        }
        if ([NSColorPanel sharedColorPanelExists] && [NSColorPanel sharedColorPanel].isVisible) {
            completion(outcome(@"unavailable"));
            return;
        }
    }
    if ([request[@"kind"] isEqual:@"font"]) {
        request = fontRequestForHost(request);
        if (!request) {
            completion(outcome(@"unavailable"));
            return;
        }
    }
    // Keep the dictionary alive for the active callback without capturing the presenter.
    NSMutableDictionary *active = _active;
    PortholeNativeUIPresentation *surface = [[PortholeNativeUIPresentation alloc] initWithRequest:request parent:parent
        presented:presented completion:^(NSDictionary *response) {
            [active removeObjectForKey:token];
            completion(response);
        }];
    _active[token] = surface;
    [surface start];
    [surface release];
}

- (BOOL)blocksParent:(NSWindow *)parent applicationModal:(BOOL)application {
    for (PortholeNativeUIPresentation *active in [_active allValues])
        if (application || active.applicationModal || active.parent == parent) return YES;
    return NO;
}

- (void)cancelRequest:(NSString *)requestID { [_active[requestID] cancel]; }

- (void)cancelForParent:(NSWindow *)parent {
    for (PortholeNativeUIPresentation *surface in [_active allValues])
        if (surface.parent == parent) [surface cancel];
}

- (void)cancelAll {
    for (PortholeNativeUIPresentation *surface in [_active allValues]) [surface cancel];
}

- (void)dealloc {
    [self cancelAll];
    [_active release];
    [super dealloc];
}
@end
