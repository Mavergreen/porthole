#import <Cocoa/Cocoa.h>
@class PortholeReplyRecovery;
@protocol PortholeReplyRecoveryDelegate <NSObject>
- (void)replyRecoveryOpenApp:(PortholeReplyRecovery *)recovery;
- (void)replyRecoveryClosed:(PortholeReplyRecovery *)recovery;
@end

// Keeps unsent or unconfirmed text copyable while the user checks the app.
// No sending or draft mutation is performed by this window.
@interface PortholeReplyRecovery : NSWindowController <NSWindowDelegate>
@property(assign) id<PortholeReplyRecoveryDelegate> delegate;
- (instancetype)initWithText:(NSString *)text status:(NSString *)status;
@end
