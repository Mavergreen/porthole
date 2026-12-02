#import <Cocoa/Cocoa.h>
@protocol PortholeFileDialogPresenting <NSObject>
- (void)beginRequest:(NSDictionary *)request parent:(NSWindow *)parent completion:(void (^)(NSUInteger response, NSDictionary *results))completion;
- (void)cancel;
@end
@class PortholeFileDialogs;
@protocol PortholeFileDialogsDelegate <NSObject>
- (NSWindow *)fileDialogs:(PortholeFileDialogs *)dialogs parentForRequest:(NSDictionary *)request;
- (void)fileDialogs:(PortholeFileDialogs *)dialogs completed:(NSDictionary *)result;
@end
@interface PortholeFileDialogs : NSObject
@property(assign,nonatomic) id<PortholeFileDialogsDelegate> delegate;
- (id)initWithPresenter:(id<PortholeFileDialogPresenting>)presenter;
- (void)enqueue:(NSDictionary *)request;
- (void)cancel:(NSString *)requestID;
- (void)cancelParentWid:(long)wid;
- (void)stop;
@end
