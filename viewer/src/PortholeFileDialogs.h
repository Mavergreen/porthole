#import <Cocoa/Cocoa.h>
@protocol PortholeFileDialogPresenting <NSObject>
- (void)beginRequest:(NSDictionary *)request parent:(NSWindow *)parent completion:(void (^)(NSUInteger response, NSDictionary *results))completion;
- (void)cancel;
@end
@class PortholeFileDialogs;
@protocol PortholeFileDialogsDelegate <NSObject>
- (NSWindow *)fileDialogs:(PortholeFileDialogs *)dialogs parentForRequest:(NSDictionary *)request;
- (void)fileDialogs:(PortholeFileDialogs *)dialogs completed:(NSDictionary *)result;
@optional
- (BOOL)fileDialogs:(PortholeFileDialogs *)dialogs canPresentWithParent:(NSWindow *)parent;
@end
@interface PortholeFileDialogs : NSObject
@property(assign,nonatomic) id<PortholeFileDialogsDelegate> delegate;
- (id)initWithPresenter:(id<PortholeFileDialogPresenting>)presenter;
- (void)enqueue:(NSDictionary *)request;
- (void)cancel:(NSString *)requestID;
- (void)cancelParentWid:(long)wid;
- (BOOL)blocksParent:(NSWindow *)parent applicationModal:(BOOL)application;
- (void)stop;
@end
