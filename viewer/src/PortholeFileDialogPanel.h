#import "PortholeFileDialogs.h"
BOOL PortholeFileDialogFilterMatchesURL(NSArray *filter, NSURL *url);
NSSavePanel *PortholeCreateFileDialogPanel(NSDictionary *request);
NSArray *PortholeFileDialogURIs(NSDictionary *request, NSArray *urls);
@interface PortholeFileDialogPanel : NSObject <PortholeFileDialogPresenting,NSOpenSavePanelDelegate>
@end
