#import <Foundation/Foundation.h>
/* Pure validation/mapping shared by panel presentation and protocol tests.
 * Chooser options use JSON strings for filesystem byte arrays after UTF-8
 * validation in the portal backend. No selected path has to exist yet. */
BOOL PortholeValidateFileDialogRequest(id request);
NSURL *PortholeMacURLForLinuxPath(NSString *path);
NSString *PortholeLinuxFileURI(NSURL *macURL);
