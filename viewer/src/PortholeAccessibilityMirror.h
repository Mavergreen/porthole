#import <Foundation/Foundation.h>

// Whatever answers the mirror's questions without waiting: PortholeAccessibilityClient, or a fake.
@protocol PortholeAccessibilitySending <NSObject>
// `reply` runs later on the main queue with the service's reply, or nil (timeout or error).
- (void)send:(NSDictionary *)body reply:(void (^)(NSDictionary *reply))reply;
@end

// The viewer's own copy of each window's accessibility tree, keyed by the service's refs, so that
// Mac accessibility questions are answered from it and never wait on Linux. What isn't held
// answers nil and is fetched in the background; events and replies keep it current, and
// `changed` says what changed so the elements can tell the Mac. Main thread only.
//
// A record is the service's record() (role, subrole, label, description, value, extents in root
// coordinates, states, actions, length, caret, selection), without "children" and "parent", which
// the mirror keeps itself. A password's record never holds its text or value, only its length.
//
// Saved structure (loadProvisional:) is held under refs "p:<window>:<path>" and marked provisional
// until the service's confirm event for that window and path: then it is held under its live ref,
// and liveRefFor: maps the old ref to the new, or it is removed, reported destroyed. A window's own
// root path maps to the window's ref from the start.
@interface PortholeAccessibilityMirror : NSObject
// `client`: anything answering -send:reply: (PortholeAccessibilitySending), retained.
- (instancetype)initWithClient:(id)client;
// Whoever the mirror asks; the elements send their actions through it too.
@property(readonly) id client;

// The held record, or nil: not held, and fetched if the ref is in a held tree. A record held from
// before a reset stays until the app's answers replace it, or a refresh finds it gone.
- (NSDictionary *)recordFor:(NSString *)ref;
// The held children refs (showing ones, as far as the service said), or nil: not held, and
// fetched if the ref is in a held tree. A list held from before a reset and not fetched since, or
// whose last fetch was late or unanswered, is fetched too (what is held answers meanwhile).
- (NSArray *)childrenOf:(NSString *)ref;
// The deepest held, showing node under the window whose frame holds `rootPoint` (root
// coordinates, as the service's extents), or the window's ref; nil for a window not held, or
// held without its own record (which is then fetched). When that node's children aren't all held,
// they are fetched.
- (NSString *)hitRef:(NSPoint)rootPoint inWindow:(NSString *)windowRef;
// Every held, showing node under the window whose frame holds `rootPoint`, topmost first (a node
// over its ancestors, a later sibling's over an earlier one's: tree order stands in for z-order,
// so a later sibling drawn behind, by a negative z-index, still ranks first). A node whose
// ancestors' frames don't all hold the point (a web page's box needn't hold what it wraps) ranks
// just over the nearest of its ancestors that holds it, and under every other node. The window
// itself is not among them. nil as hitRef:; children not held under a node holding the point are
// fetched. It looks only at the nodes holding the point, their children, and the few nodes whose
// frames aren't inside their parents'; asked again with nothing changed, it is the answer kept.
- (NSArray *)hitRefs:(NSPoint)rootPoint inWindow:(NSString *)windowRef;
// The nodes the last hit test looked at (a test's measure of its cost).
@property(readonly) NSUInteger hitVisits;
// The app's own answer for the point (the service's hit op, for X window `xid`), where the copy
// has nothing to say there: the element's ref, or nil while it is asked (without waiting; a
// stale answer is given while it is asked again; one the copy has let go of isn't). A point asked
// while another is on its way is asked once that answer lands. An element the copy doesn't hold is
// fetched below its nearest held ancestor.
- (NSString *)appHitAt:(NSPoint)rootPoint xid:(long)xid inWindow:(NSString *)windowRef;
// The ref of the element the last focus event named.
@property(readonly) NSString *focusedRef;
// The held record and children refs, or nil: never fetched, and not a question about the window.
- (NSDictionary *)heldRecordFor:(NSString *)ref;
- (NSArray *)heldChildrenOf:(NSString *)ref;
// The held parent of a node (nil for a window, or a node off every held tree).
- (NSString *)parentOf:(NSString *)ref;
// The window a held node is in (nil if none is known), a node not showing included.
- (NSString *)windowOf:(NSString *)ref;
// Starts a window's tree from the service: its first WarmLimit (2,000) showing nodes, breadth
// first, continued under each node a partial reply didn't reach (those in a list, table or outline
// first), until that many have arrived.
//
// A list fetch (a warm-up's, or one below a node) answered late, or not at all, changes nothing
// held, and nothing waits on it: the next children event on that list, reader question about it,
// hit inside it or frame refresh of its window asks again. A warm-up goes on under the next node
// it lacks.
- (void)warmWindow:(NSString *)windowRef;
// One pushed event: focus, caret, text, children, state, name, window, confirm (which names its
// window: a confirm that doesn't is ignored), or reset (the client dialed the service again, and
// what it pushed meanwhile is lost: saved nodes are reported destroyed, and each window held is
// warmed again, what is held staying until the app's answers replace it; each list held is asked
// again once, by the warm-up or a reader's question).
- (void)applyEvent:(NSDictionary *)event;
// The service's provisional records for a window (path, role, subrole, label, frame, children
// as paths), held until confirmed. Ignored when the window's live children are already held.
- (void)loadProvisional:(NSArray *)records forWindow:(NSString *)windowRef;
- (BOOL)isProvisional:(NSString *)ref;
// A confirmed provisional ref's live ref; any other ref unchanged.
- (NSString *)liveRefFor:(NSString *)ref;
// Re-fetches the frames of the window's held, showing nodes that matter (those a reader is shown,
// and those holding one, or children not held yet) in one extents request, 300 at most, round
// robin: those asked go to the back. What moved is reported once, as the window's `frame`. A node
// the service says is gone (here or in answer to any question) goes as a destroyed one does, and
// is never asked about again, nor held again from a list that still names it, until a record of
// it arrives or a reset (the window's last 4,096 gone are remembered). One answering late keeps
// the frame held, and is asked at the next refresh. A reply late as a whole is no answer.
- (void)refreshFramesOfWindow:(NSString *)windowRef;
// Something in the window may have moved (a list changed, a node was shown or hidden): its frames
// are refreshed now if a tool asked about it within the last 1.5 s, else it is marked stale and
// refreshed at the next question about it. An app's events cost nothing while nobody reads.
- (void)framesMayHaveMovedInWindow:(NSString *)windowRef;
// Warms a window never warmed, or one a list fetched since its last warm-up came back cut short
// (more than 200 nodes below it); else does nothing.
- (void)warmWindowIfStale:(NSString *)windowRef;
// The service's last `snapshot` reply for X window `xid` (a check's string-free tree of it), without
// its id, or nil: none held yet, or the one held is 5 s old or more. Either way it is asked for,
// without waiting, once at a time; no reply leaves it to be asked at the next question.
- (NSDictionary *)linuxSnapshotOf:(long)xid;
// The window's held records as the service sent them, the window's first, then breadth first: each
// with "children" (its held list: the showing ones the service named) and "parent" put back, as a
// subtree reply has them; a child no record is held for is listed, and has none. Empty for a window
// not held. What `porthole check-a11y --record` reads (PortholeLinuxRecord), to make a fixture of.
- (NSArray *)heldRecordsOfWindow:(NSString *)windowRef;
// Drops everything held for a window, without reports; replies still on the way are dropped.
- (void)forgetWindow:(NSString *)windowRef;

// Text. When a text node gains focus, its text and the boxes of the characters around its caret
// are fetched in the background; text and caret events keep them current while a tool is asking
// about its window. A password's text is
// never held or fetched, only its length. Offsets are code points, boxes root coordinates. What a
// question finds missing answers nil (or NSNotFound) and is fetched, and its arrival is reported
// as `arrived`, so readers ask again; a box's arrival is not, on the focused node, whose own
// caret and text events say what is news there.
- (NSString *)textOf:(NSString *)ref;
- (BOOL)boxOfText:(NSString *)ref from:(NSUInteger)start to:(NSUInteger)end box:(NSRect *)box;
- (NSUInteger)offsetInText:(NSString *)ref atRootPoint:(NSPoint)point;

// What changed: `what` is created (a node added to a held list, or the first record of one that
// was only listed), destroyed, children, value, title, focus, frame, selection, arrived (text or
// a box a question missed, come: readers ask again), state (a state other than focused flipped),
// selected (its selected or checked state, after its state), record (a held
// record's role, AT-SPI role, description, actions or states changed), or confirmed (a saved
// "p:<window>:<path>" ref, now held under liveRefFor:, reported before its live record is stored).
@property(copy) void (^changed)(NSString *ref, NSString *what);

// Monotonic seconds (tests inject one). While a tool keeps asking about a window, its frames are
// refreshed about once a second (see -tick); with no questions for 1.5 s, nothing is sent.
@property(copy) NSTimeInterval (^clock)(void);
// Refreshes the frames of the windows asked about within the last 1.5 s. The mirror schedules it
// itself after a question; tests call it directly.
- (void)tick;
@end
