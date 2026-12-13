#import <Cocoa/Cocoa.h>
#import "PortholeAccessibilityElement.h"

// What `porthole check-a11y` reads from a Porthole window, through Mac accessibility like any other
// tool, and how the window keeps a check that only looks from acting.
//
// A snapshot is base/porthole_a11y_check.py's string-free tree: every node is
//   {"ref", "path", "role", "subrole", "named", "states", "actions", "frame", "attrs", "text", "children"}
// and holds no name, text or value, only vocabulary words (base/porthole_a11y_vocabulary.json,
// compiled in), refs, child-index paths, counts, lengths and frames.

// The snapshot of `root` (a window's group, an element, anything answering 10.9's attribute API)
// from what each element answers: accessibilityAttributeValue: (role, subrole, title and
// description for `named`, enabled/focused/selected/expanded for states, position and size for the
// frame, children, and for text its length, selection and line count) and accessibilityActionNames.
// A role, subrole or action outside the vocabulary is "other"; an attribute outside it is left out.
// A ref is each element's PortholeRef (the group's is its window's), where it is a live service ref
// (saved structure's are null). Each node is reduced as the outside reader's are
// (PortholeAccessibilityReduction.h).
// The frame is in screen points from the top left of the main screen, as an outside reader sees it.
// Its questions are not logged (PortholeQuestionLog).
NSDictionary *PortholeAccessibilityInsideSnapshot(id root);
// Test seam: how many inside snapshots have been taken.
NSUInteger PortholeAccessibilityInsideSnapshotsTaken(void);

// What a check that only looks may not set, on an element or the window's group: AXValue,
// AXSelectedTextRange, AXSelectedRows, AXFocused. Setting one, or performing any action, while the
// mode is "observe" does nothing and counts as refused.
BOOL PortholeAccessibilityIsActingAttribute(NSString *attribute);

// A window's check mode and question log. Main thread only.
@interface PortholeAccessibilityCheck : NSObject
// Monotonic seconds (nil: the system's uptime).
@property(copy) NSTimeInterval (^clock)(void);
// "off" (the default), "observe" or "act". Back to "off" 10 minutes after it was last set: the
// check sets "off" itself on exit, and the viewer gives up on one that didn't.
@property(readonly) NSString *mode;
// Any value but the three is ignored. Leaving "off" starts a new question log.
- (void)setMode:(id)mode;
// In "observe": counts a refusal and answers YES (the act is not to happen). Else NO.
- (BOOL)refuses;
@property(readonly) NSUInteger refused;
// Whether questions are being logged (the mode isn't "off").
- (BOOL)logging;
// One question asked of an element (a vocabulary name, else "other"), with its answer's shape. Not
// logged in "off". `param` is "range", "index", "point" or nil; `answer` the value answered.
- (void)noteQuestion:(NSString *)question ref:(NSString *)ref param:(NSString *)param answer:(id)answer;
// The same for an action, answered "refused" or "nil".
- (void)noteAction:(NSString *)action ref:(NSString *)ref refused:(BOOL)refused;
// How many entries the log let go, oldest first, to keep within its 50,000 since the mode last left "off".
@property(readonly) NSUInteger dropped;
// The entries since the mode last left "off", oldest first, at most 50,000:
// {"t": ms since then, "ref", "q", "param", "answer": type name, "length": int|null, "empty": bool}.
- (NSArray *)questionLog;
@end

// A window's group's own attributes for a check (PortholeView answers them):
//   PortholeInsideSnapshot  the window's snapshot, as JSON
//   PortholeLinuxSnapshot   the service's last `snapshot` reply for the window, as JSON, or "pending"
//                           (asked when none is held or it is 5 s old, once at a time)
//   PortholeCheckMode       settable: "off", "observe", "act"
//   PortholeQuestionLog     the question log, as JSON
//   PortholeCheckStats      the client's stats counts and "refused", as JSON
//   PortholeLinuxRecord     the service's records for the window as the mirror holds them, as JSON
//                           (heldRecordsOfWindow:): names, text and all, for `porthole check-a11y
//                           --record`, which scrambles them in the container before writing anything
//   PortholeRef             the Linux window's live ref, as each element answers its own
// Only PortholeCheckMode and PortholeRef are listed in the group's accessibilityAttributeNames
// (ruling R7): a tool reading every listed attribute (Accessibility Inspector) never walks the tree
// or asks the service.
// The rest are answered when asked for by name.
NSArray *PortholeAccessibilityCheckAttributes(void);
NSArray *PortholeAccessibilityCheckListedAttributes(void);
// The value of one of them for `view`, or nil for any other attribute.
id PortholeAccessibilityCheckAttributeValue(NSView<PortholeAccessibilityHost> *view, NSString *attribute);
// Sets PortholeCheckMode; NO for any other attribute.
BOOL PortholeAccessibilityCheckSetValue(NSView<PortholeAccessibilityHost> *view, NSString *attribute, id value);
