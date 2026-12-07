// Loaded into every viewer test (DYLD_INSERT_LIBRARIES): the windows, panels and alerts a test
// opens are real and ordered in as usual, so visibility and key-window logic still run, but
// fully transparent and click-through, and a test never activates itself over the user's work.
#import <Cocoa/Cocoa.h>
#import <objc/runtime.h>

static void Hide(NSWindow *window) {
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
    Method activate = class_getInstanceMethod([NSApplication class], @selector(activateIgnoringOtherApps:));
    method_setImplementation(activate, imp_implementationWithBlock(^(NSApplication *self, BOOL flag) {
        (void)self; (void)flag;
    }));
}
