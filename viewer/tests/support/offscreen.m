// Loaded into every viewer test (DYLD_INSERT_LIBRARIES): the windows, panels and alerts a test
// opens are real and ordered in as usual, so visibility, sheet and key-window logic still run, but
// below the desktop picture, transparent and click-through, and a test never activates itself
// over the user's work.
#import <Cocoa/Cocoa.h>
#import <objc/runtime.h>

// Below the desktop picture: the lowest level there is. Sheets and child windows take their
// parent's level, and a sheet slides in through AppKit's own window-server calls at full opacity
// whatever alpha it has, so transparency alone left sheets flashing over the user's work.
static NSInteger Buried(void) {
    return CGWindowLevelForKey(kCGMinimumWindowLevelKey);
}

static void Hide(NSWindow *window) {
    window.level = Buried();
    window.alphaValue = 0;
    window.ignoresMouseEvents = YES;
}

__attribute__((constructor)) static void PortholeTestsOffscreen(void) {
    Class window = [NSWindow class];
    if (!window) return;
    {
        Method m = class_getInstanceMethod(window, @selector(orderWindow:relativeTo:));
        IMP original = method_getImplementation(m);
        method_setImplementation(m, imp_implementationWithBlock(^(NSWindow *self, NSWindowOrderingMode place, NSInteger other) {
            if (place != NSWindowOut) Hide(self);
            ((void (*)(id, SEL, NSWindowOrderingMode, NSInteger))original)(self, @selector(orderWindow:relativeTo:), place, other);
        }));
    }
    SEL senders[] = {@selector(orderFront:), @selector(makeKeyAndOrderFront:), @selector(orderFrontRegardless)};
    for (size_t i = 0; i < sizeof senders / sizeof *senders; i++) {
        SEL sel = senders[i];
        Method m = class_getInstanceMethod(window, sel);
        IMP original = method_getImplementation(m);
        method_setImplementation(m, imp_implementationWithBlock(^(NSWindow *self, id sender) {
            Hide(self);
            ((void (*)(id, SEL, id))original)(self, sel, sender);
        }));
    }
    // A test window never needs to become opaque again.
    Method alpha = class_getInstanceMethod(window, @selector(setAlphaValue:));
    IMP setAlpha = method_getImplementation(alpha);
    method_setImplementation(alpha, imp_implementationWithBlock(^(NSWindow *self, CGFloat value) {
        (void)value;
        ((void (*)(id, SEL, CGFloat))setAlpha)(self, @selector(setAlphaValue:), 0);
    }));
    // A test window never rises from there, whatever level the code under test asks for.
    Method level = class_getInstanceMethod(window, @selector(setLevel:));
    IMP setLevel = method_getImplementation(level);
    method_setImplementation(level, imp_implementationWithBlock(^(NSWindow *self, NSInteger value) {
        (void)value;
        ((void (*)(id, SEL, NSInteger))setLevel)(self, @selector(setLevel:), Buried());
    }));
    Method activate = class_getInstanceMethod([NSApplication class], @selector(activateIgnoringOtherApps:));
    method_setImplementation(activate, imp_implementationWithBlock(^(NSApplication *self, BOOL flag) {
        (void)self; (void)flag;
    }));
}
