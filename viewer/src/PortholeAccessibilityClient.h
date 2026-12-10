#import <Foundation/Foundation.h>
#import "PortholeAccessibilityMirror.h"

// Asks a Linux app's porthole-a11y service accessibility questions over its private socket,
// one JSON line per request. A private serial queue owns the socket: it writes, reads, matches
// replies to requests and times them out, so -send:reply: never waits. Use from the main thread.
@interface PortholeAccessibilityClient : NSObject <PortholeAccessibilitySending>
// Production: dials `path` (normally $TMPDIR/<slug>-a11y.sock) on first use and again after
// the socket closes, only if it is a socket owned by this user with no group/other access.
- (instancetype)initWithSocketPath:(NSString *)path;
// Test seam: an already-connected fd (one end of a socketpair). Not reconnected when closed.
- (instancetype)initWithFileDescriptor:(int)fd;
// Asks without waiting. `reply` runs on the main queue with the service's reply, or nil after
// 2 s (by `clock`; 3 s for the background fetches subtree, extents, provisional and snapshot, which the
// service answers at its own 2 s deadline), on an error reply, or when the socket can't be dialed
// or closes first. A client released before then never runs it: it is let go, on the main thread.
// Replies and events reach the main queue in the order they arrived.
- (void)send:(NSDictionary *)body reply:(void (^)(NSDictionary *reply))reply;
// Pushed events ({"event": "focus"|"caret"|"text"|"children"|"state"|"name"|"window"|
// "confirm", ...}), in arrival order, on the main queue, and {"event": "reset"} when the socket
// is dialed again after it closed (ahead of anything the new connection answers), as whatever
// the service pushed in between is lost: everything that arrived since the last
// drain in one call, with at most one drain per turn of the main run loop. Events and send
// replies that arrive during an AppKit request (beginRequest) are held until it ends.
@property(copy) void (^eventHandler)(NSArray *events);
// Monotonic seconds for -send:reply:'s timeout (tests inject one; it is called from the client's
// queue).
@property(copy) NSTimeInterval (^clock)(void);
// Test seam: returns once the client's queue has dealt with everything handed to it so far (what
// it has read is then waiting for the main queue).
- (void)waitForQueue;
// Brackets one AppKit request for the stats. Nests.
- (void)beginRequest;
- (void)endRequest;
// Per-request wall time, then per AppKit request (every request in one turn of the main run
// loop): "count N median Xms p95 Yms worst Zms requests R worst Wms stalls>100ms K", where K
// counts requests over 100 ms.
- (NSString *)statsSummary;
// The same, as numbers: count, median_ms, p95_ms, worst_ms, requests, worst_request_ms, stalls.
- (NSDictionary *)statsCounts;
// The summary on demand: each `signo` sent to the process hands `log` "[A11Y] <summary>" on the
// main queue. The signal is otherwise ignored, so it never kills the viewer.
- (void)logStatsOnSignal:(int)signo to:(void (^)(NSString *line))log;
@end
