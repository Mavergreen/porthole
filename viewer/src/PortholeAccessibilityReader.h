#import <Cocoa/Cocoa.h>
#include <unistd.h>

// Reading a running Porthole viewer's accessibility from outside, through the public AX API, as
// VoiceOver does (porthole-a11y-reader, viewer/tools/a11y-reader.m): the outside snapshot of each
// window, and the check attributes its group answers (PortholeAccessibilitySnapshot.h).

// What the reader asks of an element, and how it waits. PortholeReaderAX() asks through the AX API
// (AXUIElementRefs, 2 s timeout each); a test may answer from in-process elements instead. Values
// are Foundation objects: NSString, NSNumber, NSArray, elements, and NSValue of a top-left NSPoint,
// an NSSize or an NSRange; nil where there is none.
@protocol PortholeReaderAsking <NSObject>
- (NSArray *)attributeNamesOf:(id)element;
// One value per attribute, NSNull where there is none.
- (NSArray *)valuesOf:(id)element attributes:(NSArray *)attributes;
- (id)valueOf:(id)element attribute:(NSString *)attribute;
- (BOOL)isSettable:(NSString *)attribute of:(id)element;
- (NSArray *)actionNamesOf:(id)element;
- (BOOL)setValue:(id)value attribute:(NSString *)attribute of:(id)element;
- (BOOL)performAction:(NSString *)action of:(id)element;
// Questions that went unanswered in time so far.
- (NSUInteger)timeouts;
- (NSTimeInterval)now;
- (void)pause:(NSTimeInterval)seconds;
@end

id<PortholeReaderAsking> PortholeReaderAX(void);
// The application element of `pid`, for PortholeReaderAX().
id PortholeReaderApplication(pid_t pid);
// A value from the AX API as the protocol's (AXValueRefs of points, sizes and ranges as NSValues),
// nil for an error value.
id PortholeReaderFoundationValue(CFTypeRef value);

// Each Porthole window's group (its content view, answering PortholeCheckMode) under `app`: found
// among each AX window's children, else from the focused element up through its parents.
NSArray *PortholeReaderGroups(id app, id<PortholeReaderAsking> asker);

// The outside snapshot of a group: its tree as the AX API answers it, reduced as the inside snapshot
// is (PortholeAccessibilityReduction.h). *cut says whether a question timed out or the walk was cut.
NSDictionary *PortholeReaderOutside(id group, id<PortholeReaderAsking> asker, BOOL *cut);

// {"windows": [{"title_present", "outside", "inside", "linux", "partial"}]}, or nil when `app` has no
// Porthole window. "linux" is the service's snapshot, asked for before the walks and again after them,
// then waited for up to 10 s more while it is "pending", else null; "partial" says the outside or
// the Linux snapshot was cut short, or the Linux snapshot never came.
NSDictionary *PortholeReaderDump(id app, id<PortholeReaderAsking> asker);
// {"windows": n, "elements": the elements below every window's group in its outside snapshot,
// "linux": "pending" while any window's Linux snapshot is, else "ready"}, each asked once, nothing
// waited for; nil when `app` has no Porthole window. `porthole check-a11y` polls it until the window
// has drawn and stopped changing before it dumps.
NSDictionary *PortholeReaderSettle(id app, id<PortholeReaderAsking> asker);
// The dump of `pid`, through the AX API.
NSDictionary *PortholeReaderSnapshotOfApp(pid_t pid);

// {"windows": [{"records": the service's records as the viewer holds them (PortholeLinuxRecord),
// "window": {"size": [w, h]}}]}, or nil when `app` has no Porthole window. The one answer of the
// reader's that holds names and text: `porthole check-a11y --record` scrambles it in the app's
// container (porthole_a11y_check.py --scramble) before anything is written.
NSDictionary *PortholeReaderRecord(id app, id<PortholeReaderAsking> asker);

// Sets PortholeCheckMode ("off", "observe", "act") on every Porthole window: how many took it.
NSUInteger PortholeReaderSetMode(id app, id<PortholeReaderAsking> asker, NSString *mode);
// {"log": every window's question log, in turn; "stats": the first window's stats, "refused" summed},
// or nil when `app` has no Porthole window.
NSDictionary *PortholeReaderLog(id app, id<PortholeReaderAsking> asker);
