#import <Cocoa/Cocoa.h>

typedef void (^PortholeNativeUICompletion)(NSDictionary *response);

@interface PortholeNativeUIPresenter : NSObject
// Call on the AppKit main thread. The owner is resolved by the caller before presentation.
- (void)presentRequest:(NSDictionary *)request parent:(NSWindow *)parent
            completion:(PortholeNativeUICompletion)completion;
- (void)presentRequest:(NSDictionary *)request parent:(NSWindow *)parent
             presented:(void (^)(void))presented completion:(PortholeNativeUICompletion)completion;
- (BOOL)blocksParent:(NSWindow *)parent applicationModal:(BOOL)application;
- (void)cancelRequest:(NSString *)requestID;
- (void)cancelForParent:(NSWindow *)parent;
- (void)cancelAll;
@end
