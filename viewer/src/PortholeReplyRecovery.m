#import "PortholeReplyRecovery.h"

@implementation PortholeReplyRecovery {
    NSString *_text;
}
- (instancetype)initWithText:(NSString *)text status:(NSString *)status {
    NSWindow *window = [[[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 480, 280)
        styleMask:NSTitledWindowMask | NSClosableWindowMask backing:NSBackingStoreBuffered defer:NO] autorelease];
    if ((self = [super initWithWindow:window])) {
        _text = [text copy];
        window.title = @"Notification Reply";
        window.releasedWhenClosed = NO;
        window.delegate = self;
        NSTextField *explanation = [[[NSTextField alloc] initWithFrame:NSMakeRect(20, 214, 440, 48)] autorelease];
        explanation.stringValue = [status isEqual:@"unknown"] ?
            @"This reply was not confirmed. Check the app before trying again: it may already have been queued." :
            @"This reply could not be queued. Open the app to review it and copy your text if needed.";
        explanation.editable = NO; explanation.selectable = NO;
        explanation.bordered = NO; explanation.drawsBackground = NO;
        [window.contentView addSubview:explanation];
        NSScrollView *scroll = [[[NSScrollView alloc] initWithFrame:NSMakeRect(20, 66, 440, 138)] autorelease];
        scroll.hasVerticalScroller = YES;
        scroll.borderType = NSBezelBorder;
        NSTextView *view = [[[NSTextView alloc] initWithFrame:scroll.contentView.bounds] autorelease];
        view.string = text;
        view.editable = NO; view.selectable = YES;
        view.verticallyResizable = YES;
        view.maxSize = NSMakeSize(CGFLOAT_MAX, CGFLOAT_MAX);
        view.font = [NSFont systemFontOfSize:13];
        view.textContainer.containerSize = NSMakeSize(420, CGFLOAT_MAX);
        view.textContainer.widthTracksTextView = YES;
        scroll.documentView = view;
        [window.contentView addSubview:scroll];
        NSArray *titles = @[@"Copy Reply", @"Open App", @"Close"];
        SEL actions[] = {@selector(copyReply:), @selector(openApp:), @selector(closeRecovery:)};
        for (NSUInteger i = 0; i < titles.count; i++) {
            NSButton *button = [[[NSButton alloc] initWithFrame:NSMakeRect(20 + 150 * i, 18, 140, 32)] autorelease];
            button.title = titles[i]; button.bezelStyle = NSRoundedBezelStyle;
            button.target = self; button.action = actions[i];
            [window.contentView addSubview:button];
        }
        [window center];
    }
    return self;
}
- (void)copyReply:(id)sender {
    (void)sender;
    NSPasteboard *pasteboard = [NSPasteboard generalPasteboard];
    [pasteboard clearContents];
    [pasteboard setString:_text forType:NSPasteboardTypeString];
}
- (void)openApp:(id)sender { (void)sender; [_delegate replyRecoveryOpenApp:self]; }
- (void)closeRecovery:(id)sender { (void)sender; [self close]; }
- (void)windowWillClose:(NSNotification *)notification {
    (void)notification;
    [[self retain] autorelease];
    [_delegate replyRecoveryClosed:self];
}
- (void)dealloc { self.window.delegate = nil; [_text release]; [super dealloc]; }
@end
