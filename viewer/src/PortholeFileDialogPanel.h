#import "PortholeFileDialogs.h"
@protocol PortholePathMapper <NSObject>
- (NSURL *)nativeURLForClientLocation:(NSString *)location;
- (NSString *)clientLocationForNativeURL:(NSURL *)url;
@end

BOOL PortholeFileDialogFilterMatchesURL(NSArray *filter, NSURL *url);
NSSavePanel *PortholeCreateFileDialogPanel(NSDictionary *request);
NSArray *PortholeFileDialogURIs(NSDictionary *request, NSArray *urls);
NSArray *PortholeFileDialogLocations(NSDictionary *request, NSArray *urls, id<PortholePathMapper> mapper);
@interface PortholeFileDialogPanel : NSObject <PortholeFileDialogPresenting,NSOpenSavePanelDelegate>
- (instancetype)initWithPathMapper:(id<PortholePathMapper>)mapper;
@end
