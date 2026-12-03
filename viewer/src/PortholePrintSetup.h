#import <Cocoa/Cocoa.h>

typedef BOOL (^PortholePDFSpooler)(NSPrintInfo *printInfo, NSData *pdf, NSString *title);

@interface PortholePrintSetup : NSObject
- (instancetype)initWithSpooler:(PortholePDFSpooler)spooler;
- (BOOL)blocksParent:(NSWindow *)parent applicationModal:(BOOL)applicationModal;
- (void)presentRequest:(NSDictionary *)request parent:(NSWindow *)parent
             presented:(void (^)(void))presented completion:(void (^)(NSDictionary *))completion;
- (void)cancelRequest:(NSString *)requestID;
- (void)cancelForParent:(NSWindow *)parent;
- (NSDictionary *)recordPrintInfo:(NSPrintInfo *)printInfo title:(NSString *)title token:(NSString *)token;
- (BOOL)submitPDF:(NSData *)pdf token:(NSString *)token;
- (void)invalidate;
@end
