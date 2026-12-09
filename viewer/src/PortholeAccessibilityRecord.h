#import <Foundation/Foundation.h>

// What both the viewer's copy of a Linux app's tree and its accessibility elements need to know
// about a record the service sent, with Foundation alone.

// A password field's record: it never holds or shows text or value, only its length. The service
// leaves the text out; the viewer drops it too, should an image ever send it.
static inline BOOL PortholeIsSecure(NSDictionary *record) {
    return [record[@"subrole"] isEqual:@"AXSecureTextField"] || [record[@"atspi_role"] isEqual:@"password text"];
}
