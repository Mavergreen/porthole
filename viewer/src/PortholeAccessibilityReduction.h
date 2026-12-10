#import <Cocoa/Cocoa.h>

// How what an element answers becomes a node of a check's string-free snapshot
// (base/porthole_a11y_check.py's schema), the same way inside the viewer (PortholeAccessibilitySnapshot)
// and outside it (PortholeAccessibilityReader, through the AX API as VoiceOver reads it). Any
// difference between the two snapshots is then a difference in what was answered, never in how it
// was reduced.

// `name` where the vocabulary's list (ax_roles, ax_subroles, ax_attributes, ax_actions, ...) has it,
// else "other" (ruling R6). The vocabulary is base/porthole_a11y_vocabulary.json, compiled in.
NSString *PortholeAccessibilityWord(id name, NSString *list);
// Whether the vocabulary's list has `name`.
BOOL PortholeAccessibilityKnows(NSString *list, id name);

// A live service ref (a bus name and an object path, as porthole_a11y_check.REF), else nil: saved
// structure's "p:<window>:<path>" refs, and anything else, are left out.
NSString *PortholeAccessibilityServiceRef(id ref);

// A window group's check attributes that are answered only when asked by name, never listed (ruling
// R7), because the viewer builds them when asked: PortholeInsideSnapshot, PortholeLinuxSnapshot,
// PortholeQuestionLog, PortholeCheckStats, PortholeLinuxRecord. A reader gives them longer to come.
NSArray *PortholeAccessibilityHeavyAttributes(void);

// A position as an outside reader gets it (screen points from the top left of the screen with the
// menu bar) from a Cocoa one (from the bottom left) and the element's size.
NSPoint PortholeAccessibilityTopLeft(NSPoint position, NSSize size);

// The attributes a node is reduced from, but for those only a text's is asked for
// (AXSelectedTextRange, and AXValue, for its line count; neither for a password).
NSArray *PortholeAccessibilityNodeAttributes(void);

// One element's node, all but its "path" and "children", from:
//   names     the attributes it lists: only these are asked for, and those in the vocabulary are "attrs"
//   value     its answer for a listed attribute, as Foundation objects (NSString, NSNumber, NSValue of
//             a top-left NSPoint, an NSSize or an NSRange, NSArray of elements), nil for none
//   settable  whether it says a listed attribute is settable (AXFocused, AXValue)
//   actions   its action names
// The ref is its PortholeRef. Answers its children (AXChildren), or an empty array.
NSArray *PortholeAccessibilityFillNode(NSMutableDictionary *node, NSArray *names, id (^value)(NSString *attribute),
                                       BOOL (^settable)(NSString *attribute), NSArray *actions);

// Nodes a snapshot holds at most: past this, what is left is left out.
extern const NSUInteger PortholeAccessibilityNodeLimit;

// A tree of nodes from `root` down, depth first, each node filled by `fill` (which answers the
// element's children), with its "path" (child indices from the root: "", "0", "0/3/1") and
// "children". An element met twice (by `identity`: pointer, or isEqual: for AX elements) is
// left out the second time, as is everything past `limit` nodes, or everything left once `stop`
// says YES (asked before each node; nil: never); either of the last two sets *cut. A root cut short
// before it is filled holds only its path and is answered nil.
NSMutableDictionary *PortholeAccessibilityWalk(id root, NSPointerFunctionsOptions identity, NSUInteger limit,
                                               NSArray *(^fill)(NSMutableDictionary *node, id element),
                                               BOOL (^stop)(void), BOOL *cut);
