#import "PortholeAccessibilityMirror.h"
#import "PortholeAccessibilityRecord.h"

// Nodes per window a warm-up fetches (showing only, breadth first).
static const NSInteger PortholeMirrorWarmLimit = 2000;
// Nodes per fetch below one element: a missing record's neighbours, a changed list.
static const NSInteger PortholeMirrorFetchLimit = 200;
// What a warm-up's step costs its budget at least, however few records it brought: a round trip
// to the app, even for a list that answers with nothing.
static const NSInteger PortholeMirrorWarmStepCost = 10;
// A tool that asked within this long is still asking: its windows' frames are kept fresh.
static const NSTimeInterval PortholeMirrorAskingFor = 1.5;
// Deeper than any real tree: a hit test stops here, should a reply ever make a cycle.
static const NSUInteger PortholeMirrorMaxDepth = 256;
// Escapees (placeEscapee:) held at most: in a web page, the few boxes placed outside what holds them.
static const NSUInteger PortholeMirrorMaxEscapees = 2000;
// How often frames are refreshed while it is.
static const NSTimeInterval PortholeMirrorRefreshEvery = 1.0;
// The most characters whose held boxes a range's box is put together from.
static const NSUInteger PortholeMirrorMaxJoined = 64;
// Refs remembered gone per window (bury:): more than a chat switch lets go of at once.
static const NSUInteger PortholeMirrorMaxGraves = 4096;
// The most nodes one frame refresh asks about: the rest are asked at the next, round robin.
static const NSUInteger PortholeMirrorRefreshLimit = 300;

static NSString *PortholeMirrorString(id v) { return [v isKindOfClass:[NSString class]] ? v : nil; }
static NSArray *PortholeMirrorArray(id v) { return [v isKindOfClass:[NSArray class]] ? v : nil; }
static NSDictionary *PortholeMirrorDictionary(id v) { return [v isKindOfClass:[NSDictionary class]] ? v : nil; }
static NSNumber *PortholeMirrorNumber(id v) { return [v isKindOfClass:[NSNumber class]] ? v : nil; }

// A text node's record carries its length.
static BOOL PortholeMirrorIsText(NSDictionary *record) { return PortholeMirrorNumber(record[@"length"]) != nil; }

// Root-coordinate extents as a rect, or NO.
static BOOL PortholeMirrorRect(id extents, NSRect *rect) {
    NSArray *e = PortholeMirrorArray(extents);
    if (e.count != 4) return NO;
    for (id n in e) if (![n isKindOfClass:[NSNumber class]]) return NO;
    *rect = NSMakeRect([e[0] doubleValue], [e[1] doubleValue], [e[2] doubleValue], [e[3] doubleValue]);
    return YES;
}

// What a record may hold: never a password's text or value, and never the tree's shape, which the
// mirror keeps itself.
static NSDictionary *PortholeMirrorHeld(NSDictionary *record) {
    NSMutableDictionary *held = [[record mutableCopy] autorelease];
    [held removeObjectsForKeys:@[@"children", @"parent", @"event", @"id"]];
    if (PortholeIsSecure(record)) [held removeObjectsForKeys:@[@"value", @"text"]];
    return held;
}

@implementation PortholeAccessibilityMirror {
    id _client;
    NSMutableDictionary *_records;        // ref -> held record
    NSMutableDictionary *_children;       // ref -> [child refs], when held
    NSMutableDictionary *_parent;         // ref -> parent ref, for every ref in a held list
    NSMutableDictionary *_window;         // ref -> its window's ref, likewise
    NSMutableDictionary *_hiddenParent;   // ref not showing -> the parent that listed it
    NSMutableDictionary *_hidden;         // ref -> [its children not showing]
    NSMutableSet *_roots;                 // window refs
    NSMutableSet *_provisional;           // refs from saved structure, not yet confirmed
    NSMutableDictionary *_live;           // "p:<window>:<path>" -> the ref it was confirmed as (or the window's)
    NSMutableDictionary *_inflight;       // fetch key -> token: a reply counts only while it matches
    NSMutableSet *_again;                 // fetch keys to send once more when their reply lands
    NSMutableDictionary *_warmBudget;     // window -> nodes still to warm
    NSMutableDictionary *_warmQueue;      // window -> [refs whose children a partial reply left out]
    NSMutableDictionary *_warmAt;         // window -> the ref its warm-up is fetching below now
    NSMutableSet *_asked;                 // windows asked about since the last refresh
    NSTimeInterval _lastAsked, _lastRefresh;
    BOOL _tickScheduled;
    NSUInteger _serial;
    NSString *_focusedRef;
    NSMutableDictionary *_boxes;          // text ref -> {"start:end" -> root box}, code points
    NSMutableSet *_tell;                  // fetch keys a question missed: report their arrival
    NSMutableDictionary *_askedAt;        // window -> when a question was last about it
    NSMutableSet *_stale;                 // windows whose frames may have moved unread
    NSMutableSet *_warmed;                // windows warmed, and no list fetched since cut short
    NSMutableDictionary *_hits;           // window -> the app's last hit answer: x, y, at, ref
    NSMutableDictionary *_hitWanted;      // window -> the point asked while its hit was on its way: x, y, xid
    NSUInteger _hitVisits;
    NSUInteger _shape;                    // bumped by any change to what is held that can move a hit
    NSMutableSet *_escapees;              // nodes whose frame isn't inside their parent's (placeEscapee:)
    BOOL _escapeesFull;
    NSDictionary *_hitKept;               // the last hit: window, shape, x, y, refs, unheld
    NSMutableDictionary *_graves;         // window -> refs that came back gone, oldest first (bury:)
    NSMutableSet *_unrefreshed;           // lists held from before a reset, not fetched since
    NSMutableSet *_doubted;               // lists held whose last fetch was late or unanswered
    NSMutableDictionary *_frameQueue;     // window -> refs whose frames matter, in refresh order
    NSMutableDictionary *_snapshots;      // xid -> the service's last snapshot reply ("reply") and when ("at")
    NSMutableSet *_snapshotsAsked;        // xids whose snapshot is on its way
}

- (instancetype)initWithClient:(id)client {
    if ((self = [super init])) {
        _client = [client retain];
        _records = [[NSMutableDictionary alloc] init];
        _children = [[NSMutableDictionary alloc] init];
        _parent = [[NSMutableDictionary alloc] init];
        _window = [[NSMutableDictionary alloc] init];
        _hiddenParent = [[NSMutableDictionary alloc] init];
        _hidden = [[NSMutableDictionary alloc] init];
        _roots = [[NSMutableSet alloc] init];
        _provisional = [[NSMutableSet alloc] init];
        _live = [[NSMutableDictionary alloc] init];
        _inflight = [[NSMutableDictionary alloc] init];
        _again = [[NSMutableSet alloc] init];
        _warmBudget = [[NSMutableDictionary alloc] init];
        _warmQueue = [[NSMutableDictionary alloc] init];
        _warmAt = [[NSMutableDictionary alloc] init];
        _asked = [[NSMutableSet alloc] init];
        _boxes = [[NSMutableDictionary alloc] init];
        _tell = [[NSMutableSet alloc] init];
        _askedAt = [[NSMutableDictionary alloc] init];
        _stale = [[NSMutableSet alloc] init];
        _warmed = [[NSMutableSet alloc] init];
        _hits = [[NSMutableDictionary alloc] init];
        _hitWanted = [[NSMutableDictionary alloc] init];
        _escapees = [[NSMutableSet alloc] init];
        _graves = [[NSMutableDictionary alloc] init];
        _unrefreshed = [[NSMutableSet alloc] init];
        _doubted = [[NSMutableSet alloc] init];
        _frameQueue = [[NSMutableDictionary alloc] init];
        _snapshots = [[NSMutableDictionary alloc] init];
        _snapshotsAsked = [[NSMutableSet alloc] init];
        _lastAsked = _lastRefresh = -INFINITY;
    }
    return self;
}

- (void)dealloc {
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(tick) object:nil];
    [_client release]; [_records release]; [_children release]; [_parent release]; [_window release];
    [_hiddenParent release]; [_hidden release]; [_roots release]; [_provisional release]; [_live release];
    [_inflight release]; [_again release]; [_warmBudget release]; [_warmQueue release]; [_warmAt release];
    [_asked release]; [_focusedRef release]; [_boxes release]; [_tell release];
    [_askedAt release]; [_stale release]; [_warmed release]; [_hits release]; [_hitWanted release]; [_escapees release]; [_hitKept release]; [_graves release]; [_unrefreshed release]; [_doubted release]; [_frameQueue release]; [_snapshots release]; [_snapshotsAsked release]; [_changed release]; [_clock release];
    [super dealloc];
}

- (NSString *)focusedRef { return [[_focusedRef retain] autorelease]; }
- (id)client { return _client; }
- (NSUInteger)hitVisits { return _hitVisits; }

- (NSTimeInterval)now {
    return _clock ? _clock() : [[NSProcessInfo processInfo] systemUptime];
}

- (void)report:(NSString *)ref what:(NSString *)what {
    if (_changed && ref) _changed(ref, what);
}

- (NSString *)liveRefFor:(NSString *)ref {
    NSString *live = ref ? _live[ref] : nil;
    return live ?: ref;
}

// Held as a record, in a held list, or a window: the mirror may ask about it.
- (BOOL)knows:(NSString *)ref {
    return ref && (_records[ref] || _parent[ref] || [_roots containsObject:ref]);
}

// The topmost held ancestor of `ref` (itself, if none).
- (NSString *)topOf:(NSString *)ref {
    for (NSUInteger depth = 0; depth < PortholeMirrorMaxDepth && _parent[ref]; depth++) ref = _parent[ref];
    return ref;
}

// In a window's held tree, rather than only held on its own (a focused node off the tree).
- (BOOL)inTree:(NSString *)ref {
    return [_roots containsObject:[self topOf:ref]];
}

#pragma mark Fetching

// Sends `body` unless a fetch under `key` is already on its way. `handle` gets the reply only
// while the fetch still counts: removing what it is about, or forgetting its window, cancels it.
// A reply late as a whole ({"late": true}; extents lists its late refs instead) is no answer: nil,
// as the client's own timeout is.
- (BOOL)fetch:(NSString *)key body:(NSDictionary *)body handle:(void (^)(NSDictionary *reply))handle {
    if (_inflight[key]) return NO;
    NSNumber *token = @(++_serial);
    _inflight[key] = token;
    void (^handler)(NSDictionary *) = [[handle copy] autorelease];
    [_client send:body reply:^(NSDictionary *reply) {
        if (![_inflight[key] isEqual:token]) return;
        [_inflight removeObjectForKey:key];
        handler([PortholeMirrorNumber(reply[@"late"]) boolValue] ? nil : reply);
    }];
    return YES;
}

// The ref a character range's fetch key ("range:<start>:<end>:<ref>") is about, or nil.
static NSString *PortholeMirrorRangeRef(NSString *key) {
    if (![key hasPrefix:@"range:"]) return nil;
    NSRange start = [key rangeOfString:@":" options:0 range:NSMakeRange(6, key.length - 6)];
    if (start.location == NSNotFound) return nil;
    NSRange end = [key rangeOfString:@":" options:0 range:NSMakeRange(NSMaxRange(start), key.length - NSMaxRange(start))];
    return end.location == NSNotFound ? nil : [key substringFromIndex:NSMaxRange(end)];
}

- (void)cancel:(NSString *)ref {
    NSMutableArray *keys = [NSMutableArray array];
    for (NSString *kind in @[@"element:", @"subtree:", @"extents:", @"focus:", @"text:", @"offset:"])
        [keys addObject:[kind stringByAppendingString:ref]];
    for (NSString *key in _inflight) if ([PortholeMirrorRangeRef(key) isEqualToString:ref]) [keys addObject:key];
    for (NSString *key in keys) {
        [_inflight removeObjectForKey:key];
        [_again removeObject:key];
        [_tell removeObject:key];
    }
}

- (void)fetchRecord:(NSString *)ref {
    if ([ref hasPrefix:@"p:"]) return;   // saved structure: the service doesn't know it by that name
    [self fetch:[@"element:" stringByAppendingString:ref] body:@{@"op": @"element", @"ref": ref}
         handle:^(NSDictionary *reply) {
        if (!reply) return;
        if ([reply[@"gone"] boolValue]) { [self bury:ref]; return; }
        NSDictionary *record = PortholeMirrorDictionary(reply[@"element"]);
        if (record && [self knows:ref]) [self store:record as:ref];
    }];
}

// Everything showing below `ref`, `limit` nodes at most. A warm-up's fetch carries its window, so
// that a partial reply goes on under what it left out. One late, or not answered at all, changes
// nothing held, and the list is doubted: the next children event, reader question, hit inside it or
// frame refresh of its window asks again (once; again if that is late too). A warm-up goes on
// under the next node it lacks, and the window is warmed again when it next comes to the front.
- (BOOL)fetchBelow:(NSString *)ref limit:(NSInteger)limit warming:(NSString *)window {
    if ([ref hasPrefix:@"p:"]) return NO;
    NSString *key = [@"subtree:" stringByAppendingString:ref];
    return [self fetch:key body:@{@"op": @"subtree", @"ref": ref, @"limit": @(limit)} handle:^(NSDictionary *reply) {
        if (reply && ![reply[@"gone"] boolValue] && [self knows:ref]) {
            // A list fetched on its own and cut short: the window's next warm-up fills it in.
            NSString *of = window ? nil : [self windowOf:ref];
            if (of && [reply[@"truncated"] boolValue]) [_warmed removeObject:of];
            [self applySubtree:reply under:ref warming:window];
        } else if ([reply[@"gone"] boolValue]) {
            [self bury:ref];
            if (window) [self continueWarming:window after:0 lacking:@[]];   // under the next one
        } else {
            if (_children[ref] && [self knows:ref]) [_doubted addObject:ref];
            if (window) {
                if (!reply) [_warmed removeObject:window];
                [self continueWarming:window after:0 lacking:@[]];   // under the next one
            }
        }
        if ([_again containsObject:key]) {
            [_again removeObject:key];
            if ([self knows:ref]) [self fetchBelow:ref limit:PortholeMirrorFetchLimit warming:nil];
        }
    }];
}

// A list under `ref` changed: fetch it again, or once more after the fetch already on its way.
- (void)refetchBelow:(NSString *)ref {
    NSString *key = [@"subtree:" stringByAppendingString:ref];
    if (_inflight[key]) [_again addObject:key];
    else [self fetchBelow:ref limit:PortholeMirrorFetchLimit warming:nil];
}

#pragma mark Holding

// A list item is a row of the list, table or outline that holds it. The service says so only when
// it read that list in the same walk; a record that comes without it (a focus or typing event, an
// element fetch, a walk rooted at the item) says group. The list held above it decides, and with
// none held, the row it was stays one until a walk says otherwise.
static NSDictionary *PortholeMirrorPlaced(NSDictionary *held, NSDictionary *old, NSDictionary *parent) {
    if (![held[@"atspi_role"] isEqual:@"list item"] || [held[@"role"] isEqual:@"AXRow"]) return held;
    NSString *above = PortholeMirrorString(parent[@"role"]);
    BOOL row = above ? [@[@"AXList", @"AXTable", @"AXOutline"] containsObject:above] : [old[@"role"] isEqual:@"AXRow"];
    if (!row) return held;
    NSMutableDictionary *placed = [[held mutableCopy] autorelease];
    placed[@"role"] = @"AXRow";
    placed[@"subrole"] = [NSNull null];
    return placed;
}

// Stores a record, reporting what a held record changed: title, value, frame, selection.
- (void)store:(NSDictionary *)record as:(NSString *)ref {
    if (_graves.count) [self unbury:ref];   // a record of it: it is there after all
    NSDictionary *old = [[_records[ref] retain] autorelease];
    NSDictionary *held = PortholeMirrorPlaced(PortholeMirrorHeld(record), old, _records[_parent[ref] ?: @""]);
    BOOL placed = !old || ![old[@"extents"] ?: @0 isEqual:held[@"extents"] ?: @0];
    if (placed || [_provisional containsObject:ref] || ![old[@"states"] ?: @0 isEqual:held[@"states"] ?: @0])
        _shape++;
    _records[ref] = held;
    if (placed) [self placeEscapeesAt:ref];
    [_provisional removeObject:ref];   // the app's own word now
    if (!old) {   // a reader may have seen it as an empty group meanwhile
        if (_parent[ref]) [self report:ref what:@"created"];
        return;
    }
    if (![old[@"extents"] isEqual:held[@"extents"]]) [_boxes removeObjectForKey:ref];
    // What it is, as against what it says: a reader's view of the tree may hang on it.
    for (NSString *key in @[@"role", @"atspi_role", @"description", @"actions", @"states"])
        if ((old[key] || held[key]) && ![old[key] isEqual:held[key]]) { [self report:ref what:@"record"]; break; }
    NSArray *checks = @[@[@"label", @"title"], @[@"value", @"value"], @[@"length", @"value"],
                        @[@"extents", @"frame"], @[@"caret", @"selection"], @[@"selection", @"selection"]];
    NSMutableArray *told = [NSMutableArray array];
    for (NSArray *check in checks) {
        id was = old[check[0]], is = held[check[0]];
        if ((was || is) && ![was isEqual:is] && ![told containsObject:check[1]]) {
            [told addObject:check[1]];
            [self report:ref what:check[1]];
        }
    }
}

// Places `kids` as `ref`'s children. What left is removed, unless it is saved structure waiting
// for its confirm; what joined a list that was held is reported created.
- (void)setChildren:(NSArray *)kids of:(NSString *)ref {
    kids = [self withoutGraves:kids];
    NSArray *old = [[_children[ref] retain] autorelease];
    if (!old || ![old isEqualToArray:kids]) _shape++;
    _children[ref] = [[kids copy] autorelease];
    [_unrefreshed removeObject:ref];   // the app's word on it, since any reset
    [_doubted removeObject:ref];
    NSString *window = _window[ref];
    NSSet *was = old ? [NSSet setWithArray:old] : nil, *is = [NSSet setWithArray:kids];
    for (NSString *kid in kids) {
        BOOL joined = was && ![was containsObject:kid] && ![self knows:kid];
        _parent[kid] = ref;
        if (window) _window[kid] = window;
        [self placeEscapee:kid];
        [_hiddenParent removeObjectForKey:kid];
        if (joined) [self report:kid what:@"created"];
    }
    for (NSString *kid in old) {
        if ([is containsObject:kid] || ![_parent[kid] isEqual:ref]) continue;
        if ([_provisional containsObject:kid]) [_parent removeObjectForKey:kid];
        else [self remove:kid report:YES];
    }
    if (!old || ![old isEqualToArray:kids]) [self report:ref what:@"children"];
}

// Takes a node and all below it out of the mirror; replies about any of them are dropped.
- (void)remove:(NSString *)ref report:(BOOL)report {
    _shape++;
    NSMutableArray *stack = [NSMutableArray arrayWithObject:ref];
    NSString *parent = [[_parent[ref] retain] autorelease];
    NSString *window = [[_window[ref] retain] autorelease];
    while (stack.count) {
        NSString *r = [[stack.lastObject retain] autorelease];
        [stack removeLastObject];
        for (NSString *kid in _children[r])
            if ([_parent[kid] isEqual:r]) [stack addObject:kid];
        for (NSString *hidden in _hidden[r])
            if ([_hiddenParent[hidden] isEqual:r]) [_hiddenParent removeObjectForKey:hidden];
        [_hidden removeObjectForKey:r];
        [_records removeObjectForKey:r];
        [_children removeObjectForKey:r];
        [_parent removeObjectForKey:r];
        [_window removeObjectForKey:r];
        [_escapees removeObject:r];
        [_unrefreshed removeObject:r];
        [_doubted removeObject:r];
        for (NSString *w in [_hits allKeys])   // the app's answer named it: it is asked again
            if ([_hits[w][@"ref"] isEqual:r]) [_hits removeObjectForKey:w];
        [_provisional removeObject:r];
        [_roots removeObject:r];
        [_boxes removeObjectForKey:r];
        [_askedAt removeObjectForKey:r];
        [_stale removeObject:r];
        [_warmed removeObject:r];
        [_warmBudget removeObjectForKey:r];
        [_warmQueue removeObjectForKey:r];
        [_warmAt removeObjectForKey:r];
        [self cancel:r];
        if ([_focusedRef isEqual:r]) { [_focusedRef release]; _focusedRef = nil; }
        if (report) [self report:r what:@"destroyed"];
    }
    NSMutableArray *siblings = parent ? [[_children[parent] mutableCopy] autorelease] : nil;
    if ([siblings containsObject:ref]) {
        [siblings removeObject:ref];
        _children[parent] = siblings;
        // A popup's window is also a node of its owner's tree, whose readers are told even when
        // the popup's own view, going away, isn't.
        if (report || (window && _window[parent] && ![_window[parent] isEqual:window]))
            [self report:parent what:@"children"];
    }
}

// The app said it no longer has the node: it goes as a destroyed node does (its subtree, its place
// in its parent's list, what is held of it), and is never asked about again, nor held again from a
// list that still names it, until a record of it comes (it is there after all) or a reset.
- (void)bury:(NSString *)ref {
    NSString *window = [self windowOf:ref] ?: @"";
    NSMutableOrderedSet *graves = _graves[window];
    if (!graves) _graves[window] = graves = [NSMutableOrderedSet orderedSet];
    [graves removeObject:ref];
    [graves addObject:ref];
    while (graves.count > PortholeMirrorMaxGraves) [graves removeObjectAtIndex:0];
    if ([self knows:ref]) [self remove:ref report:YES];
}

- (BOOL)buried:(NSString *)ref {
    for (NSString *window in _graves) if ([_graves[window] containsObject:ref]) return YES;
    return NO;
}

- (void)unbury:(NSString *)ref {
    for (NSString *window in _graves) [_graves[window] removeObject:ref];
}

// A list without the refs that came back gone.
- (NSArray *)withoutGraves:(NSArray *)refs {
    if (!_graves.count) return refs;
    NSMutableArray *kept = [NSMutableArray arrayWithCapacity:refs.count];
    for (NSString *ref in refs) if (![self buried:ref]) [kept addObject:ref];
    return kept;
}

// A subtree reply under `root`. A complete one lists only what is showing; a partial one leaves
// lists that lack records as they came, and a warm-up goes on under them.
- (void)applySubtree:(NSDictionary *)reply under:(NSString *)root warming:(NSString *)window {
    NSArray *records = PortholeMirrorArray(reply[@"records"]);
    BOOL truncated = [reply[@"truncated"] boolValue];
    NSMutableSet *arrived = [NSMutableSet set];
    for (id r in records) if (PortholeMirrorString(PortholeMirrorDictionary(r)[@"ref"])) [arrived addObject:r[@"ref"]];
    if (_graves.count) for (NSString *ref in arrived) [self unbury:ref];   // there after all
    NSMutableArray *lacking = [NSMutableArray array];
    for (id r in records) {
        NSDictionary *record = PortholeMirrorDictionary(r);
        NSString *ref = PortholeMirrorString(record[@"ref"]);
        if (!ref || ![self knows:ref]) continue;   // whatever placed it was removed meanwhile
        [self store:record as:ref];
        NSMutableArray *kids = [NSMutableArray array], *hidden = [NSMutableArray array];
        for (id kid in PortholeMirrorArray(record[@"children"]))
            if (PortholeMirrorString(kid) && ![self buried:kid]) [[arrived containsObject:kid] ? kids : hidden addObject:kid];
        if (truncated && hidden.count) {   // the warm-up goes on under those it didn't reach
            [kids setArray:[self withoutGraves:PortholeMirrorArray(record[@"children"])]];
            [lacking addObjectsFromArray:hidden];
            [hidden removeAllObjects];
        }
        [self setChildren:kids of:ref];
        _hidden[ref] = hidden;
        for (NSString *kid in hidden) _hiddenParent[kid] = ref;
    }
    // A root that isn't showing has nothing showing below it.
    if (!truncated && ![arrived containsObject:root] && [self knows:root]) [self setChildren:@[] of:root];
    if (window) [self continueWarming:window after:records.count lacking:lacking];
}

#pragma mark Questions

- (void)asked:(NSString *)ref {
    NSString *window = [self windowOf:ref];   // a hidden node's too, through the list that holds it
    if (!window) return;
    [_asked addObject:window];
    _lastAsked = [self now];
    _askedAt[window] = @(_lastAsked);
    if ([_stale containsObject:window]) {   // it may have moved while nobody read it
        [_stale removeObject:window];
        [self refreshFramesOfWindow:window];
    }
    if (_tickScheduled) return;
    _tickScheduled = YES;
    [self performSelector:@selector(tick) withObject:nil afterDelay:PortholeMirrorRefreshEvery];
}

- (NSDictionary *)recordFor:(NSString *)ref {
    ref = [self liveRefFor:ref];
    if (![self knows:ref]) return nil;
    [self asked:ref];
    NSDictionary *record = _records[ref];
    if (!record) [self fetchRecord:ref];
    return record;
}

- (NSArray *)childrenOf:(NSString *)ref {
    ref = [self liveRefFor:ref];
    if (![self knows:ref]) return nil;
    [self asked:ref];
    NSArray *kids = _children[ref];
    if (!kids || [self unsure:ref]) [self fetchBelow:ref limit:PortholeMirrorFetchLimit warming:nil];
    return kids;
}

// A list held that the app hasn't told since a reset, or whose last fetch was late.
- (BOOL)unsure:(NSString *)ref {
    return [_unrefreshed containsObject:ref] || [_doubted containsObject:ref];
}

- (NSDictionary *)heldRecordFor:(NSString *)ref {
    return ref ? _records[[self liveRefFor:ref]] : nil;
}

- (NSArray *)heldChildrenOf:(NSString *)ref {
    return ref ? _children[[self liveRefFor:ref]] : nil;
}

- (NSString *)parentOf:(NSString *)ref {
    return ref ? _parent[[self liveRefFor:ref]] : nil;
}

- (NSString *)windowOf:(NSString *)ref {
    ref = [self liveRefFor:ref];
    if (!ref) return nil;
    NSString *window = _window[ref];
    NSString *hiddenParent = _hiddenParent[ref];
    return window ?: (hiddenParent ? _window[hiddenParent] : nil);
}

- (BOOL)isShowing:(NSString *)ref {
    return [_provisional containsObject:ref] || [PortholeMirrorArray(_records[ref][@"states"]) containsObject:@"showing"];
}

- (NSString *)hitRef:(NSPoint)rootPoint inWindow:(NSString *)windowRef {
    NSArray *refs = [self hitRefs:rootPoint inWindow:windowRef];
    return refs ? refs.firstObject ?: [self liveRefFor:windowRef] : nil;
}

// Whether a held node's frame holds a root point.
- (BOOL)node:(NSString *)node holds:(NSPoint)p {
    NSRect frame;
    return PortholeMirrorRect(_records[node][@"extents"], &frame) &&
           p.x >= NSMinX(frame) && p.x < NSMaxX(frame) && p.y >= NSMinY(frame) && p.y < NSMaxY(frame);
}

// Escapees: held nodes whose frame isn't inside their parent's (a web page's box needn't hold
// what it wraps), kept as frames and lists arrive. A node holding a point whose ancestors' frames
// don't all hold it is one, or below one that does: so they are all a hit looks at off the run of
// frames holding the point. A window's children never are: the window holds every point.
- (void)placeEscapee:(NSString *)ref {
    NSString *parent = _parent[ref];
    NSRect frame, holder;
    BOOL escapes = parent && ![_roots containsObject:parent] &&
        PortholeMirrorRect(_records[ref][@"extents"], &frame) && NSWidth(frame) > 0 && NSHeight(frame) > 0 &&
        !(PortholeMirrorRect(_records[parent][@"extents"], &holder) && NSContainsRect(holder, frame));
    if (!escapes) [_escapees removeObject:ref];
    else if (_escapees.count < PortholeMirrorMaxEscapees) [_escapees addObject:ref];
    else if (![_escapees containsObject:ref] && !_escapeesFull) {
        _escapeesFull = YES;
        NSLog(@"[A11Y] more than %lu nodes outside their parents' frames: a hit may miss those past them",
              (unsigned long)PortholeMirrorMaxEscapees);
    }
}

// A node's frame or parent changed: it, and its children against it.
- (void)placeEscapeesAt:(NSString *)ref {
    [self placeEscapee:ref];
    for (NSString *kid in _children[ref]) [self placeEscapee:kid];
}

// Whether a node is where a hit in the window can find it: in the window's tree, held, and showing
// all the way up.
- (BOOL)reachable:(NSString *)ref inWindow:(NSString *)window {
    NSString *up = ref;
    for (NSUInteger depth = 0; depth < PortholeMirrorMaxDepth && up; depth++) {
        if ([up isEqual:window]) return YES;
        if (!_records[up] || ![self isShowing:up]) return NO;
        up = _parent[up];
    }
    return NO;
}

// A node's place in pre-order, as its child indexes from the top of its tree: of two places, the
// one that sorts later is drawn over the other.
- (NSArray *)placeOf:(NSString *)ref {
    NSMutableArray *place = [NSMutableArray array];
    NSString *up;
    for (NSUInteger depth = 0; depth < PortholeMirrorMaxDepth && (up = _parent[ref]); depth++, ref = up)
        [place insertObject:@([_children[up] indexOfObject:ref]) atIndex:0];
    return place;
}

static NSComparisonResult PortholeMirrorComparePlaces(NSArray *a, NSArray *b) {
    for (NSUInteger i = 0; i < a.count && i < b.count; i++) {
        NSComparisonResult order = [a[i] compare:b[i]];
        if (order != NSOrderedSame) return order;
    }
    return a.count < b.count ? NSOrderedAscending : a.count > b.count ? NSOrderedDescending : NSOrderedSame;
}

// The nodes under `from` (itself included, unless it is the window) whose frames hold the point
// all the way down from it, in pre-order, into `found`; the last of them some of whose children
// aren't held, or whose list is unsure, into `unheld`.
- (void)descend:(NSString *)from window:(NSString *)window to:(NSPoint)p found:(NSMutableArray *)found
           seen:(NSMutableSet *)seen unheld:(NSString **)unheld {
    NSMutableArray *stack = [NSMutableArray arrayWithObject:from];
    NSMutableArray *depths = [NSMutableArray arrayWithObject:@0];
    while (stack.count) {
        NSString *node = [[stack.lastObject retain] autorelease];
        NSUInteger depth = [depths.lastObject unsignedIntegerValue];
        [stack removeLastObject];
        [depths removeLastObject];
        if (![node isEqual:window]) [found addObject:node];
        NSArray *kids = _children[node];
        BOOL lacking = kids == nil || [self unsure:node];
        if (depth < PortholeMirrorMaxDepth)
            for (NSString *kid in [kids reverseObjectEnumerator]) {   // popped first to last
                if (!_records[kid]) { lacking = YES; continue; }
                _hitVisits++;
                if ([seen containsObject:kid] || ![self isShowing:kid] || ![self node:kid holds:p]) continue;
                [seen addObject:kid];   // and a reply that made a cycle goes round once
                [stack addObject:kid];
                [depths addObject:@(depth + 1)];
            }
        if (lacking) *unheld = node;
    }
}

- (NSArray *)hitRefs:(NSPoint)rootPoint inWindow:(NSString *)windowRef {
    NSString *window = [self liveRefFor:windowRef];
    if (![_roots containsObject:window]) return nil;
    if (!_records[window]) {   // its saved structure went, and its warm-up failed: fetch it now
        [self fetchBelow:window limit:PortholeMirrorFetchLimit warming:nil];
        return nil;
    }
    [self asked:window];
    _hitVisits = 0;
    NSDictionary *kept = _hitKept;
    if (kept && [kept[@"window"] isEqual:window] && [kept[@"shape"] unsignedIntegerValue] == _shape &&
        [kept[@"x"] doubleValue] == rootPoint.x && [kept[@"y"] doubleValue] == rootPoint.y) {
        NSString *unheld = PortholeMirrorString(kept[@"unheld"]);
        if (unheld) [self fetchBelow:unheld limit:PortholeMirrorFetchLimit warming:nil];
        return [[kept[@"refs"] retain] autorelease];
    }
    // The nodes holding the point all the way down from the window, in pre-order: the last is
    // drawn over the rest. Only these and their children are looked at.
    NSMutableArray *chain = [NSMutableArray array];
    NSMutableSet *seen = [NSMutableSet setWithObject:window];
    NSString *unheld = nil, *strayUnheld = nil;
    [self descend:window window:window to:rootPoint found:chain seen:seen unheld:&unheld];
    // Then those whose ancestors' frames don't all hold it, found from the escapees: each one
    // holding the point, and all below it holding it too.
    NSMutableArray *strays = [NSMutableArray array];
    for (NSString *escapee in _escapees) {
        _hitVisits++;
        if ([seen containsObject:escapee] || ![self node:escapee holds:rootPoint] ||
            ![self reachable:escapee inWindow:window]) continue;
        [seen addObject:escapee];
        NSString *lacking = nil;
        [self descend:escapee window:window to:rootPoint found:strays seen:seen unheld:&lacking];
        if (lacking && (!strayUnheld ||
                        PortholeMirrorComparePlaces([self placeOf:lacking], [self placeOf:strayUnheld]) == NSOrderedDescending))
            strayUnheld = lacking;
    }
    if (strayUnheld && (!unheld ||
                        PortholeMirrorComparePlaces([self placeOf:strayUnheld], [self placeOf:unheld]) == NSOrderedDescending))
        unheld = strayUnheld;
    if (unheld) [self fetchBelow:unheld limit:PortholeMirrorFetchLimit warming:nil];
    // Topmost first. A stray is drawn over the nodes holding the point above it, and under the
    // others: so it goes just before the nearest of its ancestors that holds the point (a page's
    // document never hides what it wraps, and a row scrolled out of its list doesn't cover the
    // toolbar's button). Strays among themselves go by their places.
    NSMutableDictionary *places = [NSMutableDictionary dictionaryWithCapacity:strays.count];
    for (NSString *stray in strays) places[stray] = [self placeOf:stray];
    [strays sortUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
        return PortholeMirrorComparePlaces(places[b], places[a]);
    }];
    NSSet *chained = [NSSet setWithArray:chain];
    NSMutableDictionary *before = [NSMutableDictionary dictionary];   // chain node -> strays just above it
    NSMutableArray *last = [NSMutableArray array];
    for (NSString *stray in strays) {
        NSString *up = stray;
        for (NSUInteger depth = 0; depth < PortholeMirrorMaxDepth && (up = _parent[up]) && ![chained containsObject:up]; depth++) {}
        if (![chained containsObject:up]) up = nil;   // none holds it: under every other node
        NSMutableArray *bucket = up ? before[up] : last;
        if (!bucket) before[up] = bucket = [NSMutableArray array];
        [bucket addObject:stray];
    }
    NSMutableArray *refs = [NSMutableArray arrayWithCapacity:chain.count + strays.count];
    for (NSString *node in [chain reverseObjectEnumerator]) {
        [refs addObjectsFromArray:before[node] ?: @[]];
        [refs addObject:node];
    }
    [refs addObjectsFromArray:last];
    [_hitKept release];
    _hitKept = [@{@"window": window, @"shape": @(_shape), @"x": @(rootPoint.x), @"y": @(rootPoint.y),
                  @"refs": refs, @"unheld": unheld ?: (id)[NSNull null]} retain];
    return refs;
}

- (NSString *)appHitAt:(NSPoint)rootPoint xid:(long)xid inWindow:(NSString *)windowRef {
    NSString *window = [self liveRefFor:windowRef];
    if (![_roots containsObject:window] || !xid) return nil;
    NSDictionary *last = _hits[window];
    BOOL here = last && [last[@"x"] doubleValue] == round(rootPoint.x) && [last[@"y"] doubleValue] == round(rootPoint.y);
    NSString *ref = here ? PortholeMirrorString(last[@"ref"]) : nil;
    if (here && [self now] - [last[@"at"] doubleValue] <= PortholeMirrorAskingFor) return ref;
    double x = round(rootPoint.x), y = round(rootPoint.y);
    BOOL sent = [self fetch:[@"hit:" stringByAppendingString:window]
                       body:@{@"op": @"hit", @"xid": @(xid), @"x": @(x), @"y": @(y)} handle:^(NSDictionary *reply) {
        // The point a reader asked about meanwhile, if another: asked next.
        NSDictionary *wanted = [[_hitWanted[window] retain] autorelease];
        [_hitWanted removeObjectForKey:window];
        if (!reply || ![_roots containsObject:window]) return;
        NSString *found = PortholeMirrorString(PortholeMirrorDictionary(reply[@"element"])[@"ref"]);
        _hits[window] = @{@"x": @(x), @"y": @(y), @"at": @([self now]), @"ref": found ?: (id)[NSNull null]};
        if (found && ![self knows:found] && ![self buried:found]) {
            // Not held: fetched below its nearest held ancestor, so it has a place among its parents.
            for (id brief in PortholeMirrorArray(reply[@"ancestors"])) {
                NSString *up = PortholeMirrorString(PortholeMirrorDictionary(brief)[@"ref"]);
                if (up && [self knows:up]) { [self fetchBelow:up limit:PortholeMirrorFetchLimit warming:nil]; break; }
            }
        }
        if (wanted && ([wanted[@"x"] doubleValue] != x || [wanted[@"y"] doubleValue] != y))
            (void)[self appHitAt:NSMakePoint([wanted[@"x"] doubleValue], [wanted[@"y"] doubleValue])
                             xid:[wanted[@"xid"] longValue] inWindow:window];
    }];
    if (!sent) _hitWanted[window] = @{@"x": @(x), @"y": @(y), @"xid": @(xid)};
    return ref;
}

#pragma mark Windows

// A held snapshot older than this is asked again.
static const NSTimeInterval PortholeMirrorSnapshotLasts = 5.0;

- (NSArray *)heldRecordsOfWindow:(NSString *)windowRef {
    NSMutableArray *records = [NSMutableArray array];
    NSString *root = [self liveRefFor:windowRef];
    if (!root || !_records[root]) return records;
    NSMutableArray *queue = [NSMutableArray arrayWithObject:root];
    NSMutableSet *seen = [NSMutableSet setWithObject:root];
    for (NSUInteger i = 0; i < queue.count; i++) {
        NSString *ref = queue[i];
        NSDictionary *held = _records[ref];
        if (!held) continue;
        NSMutableDictionary *record = [[held mutableCopy] autorelease];
        NSArray *kids = _children[ref] ?: @[];
        record[@"children"] = kids;
        record[@"parent"] = (i && _parent[ref]) ? _parent[ref] : [NSNull null];
        [records addObject:record];
        for (NSString *kid in kids)
            if (![seen containsObject:kid]) { [seen addObject:kid]; [queue addObject:kid]; }
    }
    return records;
}

- (NSDictionary *)linuxSnapshotOf:(long)xid {
    if (!xid) return nil;
    NSNumber *key = @(xid);
    NSDictionary *held = _snapshots[key];
    if (held && [self now] - [held[@"at"] doubleValue] < PortholeMirrorSnapshotLasts) return held[@"reply"];
    if ([_snapshotsAsked containsObject:key]) return nil;
    [_snapshotsAsked addObject:key];
    [_client send:@{@"op": @"snapshot", @"xid": key} reply:^(NSDictionary *reply) {
        [_snapshotsAsked removeObject:key];
        if (!PortholeMirrorDictionary(reply)) return;
        NSMutableDictionary *kept = [[reply mutableCopy] autorelease];
        [kept removeObjectForKey:@"id"];
        _snapshots[key] = @{@"reply": kept, @"at": @([self now])};
    }];
    return nil;
}

- (void)addWindow:(NSString *)window {
    _shape++;
    [_roots addObject:window];
    _window[window] = window;
    for (NSString *kid in _children[window]) [self placeEscapee:kid];
}

// A tool asked about the window within the last PortholeMirrorAskingFor.
- (BOOL)isRead:(NSString *)window {
    NSNumber *at = window ? _askedAt[window] : nil;
    return at && [self now] - at.doubleValue <= PortholeMirrorAskingFor;
}

- (void)framesMayHaveMovedInWindow:(NSString *)windowRef {
    NSString *window = [self liveRefFor:windowRef];
    if (![_roots containsObject:window]) return;
    if ([self isRead:window]) { [self refreshFramesOfWindow:window]; return; }
    [_stale addObject:window];   // refreshed at the next question: its lists are kept by their own events
}

- (void)warmWindowIfStale:(NSString *)windowRef {
    NSString *window = [self liveRefFor:windowRef];
    if (![_warmed containsObject:window]) [self warmWindow:window];
}

- (void)warmWindow:(NSString *)windowRef {
    [self addWindow:windowRef];
    [_warmed addObject:windowRef];
    [_stale removeObject:windowRef];
    // Warming already, unless what it was fetching was dropped meanwhile.
    NSString *at = _warmAt[windowRef];
    if (at && _inflight[[@"subtree:" stringByAppendingString:at]]) return;
    _warmBudget[windowRef] = @(PortholeMirrorWarmLimit);
    _warmQueue[windowRef] = [NSMutableArray array];
    _warmAt[windowRef] = windowRef;
    if (![self fetchBelow:windowRef limit:PortholeMirrorWarmLimit warming:windowRef]) [self stopWarming:windowRef];
}

// Whether a node a warm-up didn't reach is a row, or in one: a list's, table's or outline's
// contents, which a reader walks first, go before deep content elsewhere.
- (BOOL)inAList:(NSString *)ref {
    NSDictionary *parent = _records[_parent[ref] ?: _hiddenParent[ref] ?: @""];
    NSString *role = PortholeMirrorString(parent[@"role"]), *atspi = PortholeMirrorString(parent[@"atspi_role"]);
    return (role && [@[@"AXList", @"AXTable", @"AXOutline", @"AXRow"] containsObject:role]) ||
           (atspi && [@[@"list", @"list box", @"table", @"tree", @"tree table", @"table row", @"list item",
                        @"tree item", @"table cell"] containsObject:atspi]);
}

- (void)continueWarming:(NSString *)window after:(NSUInteger)arrived lacking:(NSArray *)lacking {
    if (!_warmBudget[window]) return;
    NSInteger budget = [_warmBudget[window] integerValue] - MAX((NSInteger)arrived, PortholeMirrorWarmStepCost);
    NSMutableArray *queue = _warmQueue[window];
    // Breadth first, lists first: what is in a list goes after the lists' already queued, ahead of
    // the rest.
    NSUInteger lists = 0;
    while (lists < queue.count && [self inAList:queue[lists]]) lists++;
    for (NSString *ref in lacking) {
        if ([self inAList:ref]) [queue insertObject:ref atIndex:lists++];
        else [queue addObject:ref];
    }
    while (budget > 0 && queue.count) {
        NSString *next = [[queue[0] retain] autorelease];
        [queue removeObjectAtIndex:0];
        // Fetched meanwhile, or gone; but a list held from before a reset is asked again.
        if ((_children[next] && ![self unsure:next]) || ![self knows:next]) continue;
        _warmBudget[window] = @(budget);
        _warmAt[window] = next;
        if ([self fetchBelow:next limit:budget warming:window]) return;
    }
    [self stopWarming:window];
}

- (void)stopWarming:(NSString *)window {
    [_warmBudget removeObjectForKey:window];
    [_warmQueue removeObjectForKey:window];
    [_warmAt removeObjectForKey:window];
}

- (void)forgetWindow:(NSString *)windowRef {
    [self dropWindow:[self liveRefFor:windowRef] report:NO];
}

// A window and all held for it: its tree, saved nodes a live list replaced (still waiting for
// their confirm), a focused node off its tree, and the saved refs that named any of them.
- (void)dropWindow:(NSString *)window report:(BOOL)report {
    [self remove:window report:report];
    for (NSString *ref in [_window allKeysForObject:window])
        if (_window[ref]) [self remove:ref report:report];   // unless it went with one before it
    [_asked removeObject:window];
    [_graves removeObjectForKey:window];
    [_hits removeObjectForKey:window];
    [_hitWanted removeObjectForKey:window];
    [_frameQueue removeObjectForKey:window];
    for (NSString *saved in [_live allKeysForObject:window]) [_live removeObjectForKey:saved];
    for (NSString *saved in [_live allKeys])
        if (![self knows:_live[saved]]) [_live removeObjectForKey:saved];
}

#pragma mark Saved structure

// A saved node's ref: scoped to its window, as two windows of one role (a main window and a compose
// window) may hold the same paths.
static NSString *PortholeMirrorSavedRef(NSString *window, NSString *path) {
    return [NSString stringWithFormat:@"p:%@:%@", window, path];
}

- (void)loadProvisional:(NSArray *)records forWindow:(NSString *)windowRef {
    if (_children[windowRef] && ![_provisional containsObject:windowRef]) return;   // live already
    [self addWindow:windowRef];   // and what a hit keeps goes
    NSMutableDictionary *byRef = [NSMutableDictionary dictionary];
    NSString *rootPath = nil;
    for (id r in records) {
        NSDictionary *node = PortholeMirrorDictionary(r);
        NSString *path = PortholeMirrorString(node[@"path"]);
        if (!path) continue;
        if (!rootPath && [path rangeOfString:@"/"].location == NSNotFound) rootPath = path;
        byRef[PortholeMirrorSavedRef(windowRef, path)] = node;
    }
    if (!rootPath) return;
    NSString *rootRef = PortholeMirrorSavedRef(windowRef, rootPath);
    _live[rootRef] = windowRef;
    for (NSString *pref in byRef) {
        NSDictionary *node = byRef[pref];
        BOOL isRoot = [pref isEqualToString:rootRef];
        NSString *ref = isRoot ? windowRef : pref;
        NSMutableArray *kids = [NSMutableArray array];
        for (id path in PortholeMirrorArray(node[@"children"])) {
            NSString *kid = PortholeMirrorString(path) ? PortholeMirrorSavedRef(windowRef, path) : nil;
            if (kid && byRef[kid]) [kids addObject:kid];
        }
        if (!isRoot || !_records[windowRef]) {
            NSMutableDictionary *record = [NSMutableDictionary dictionaryWithDictionary:@{@"ref": ref}];
            for (NSString *key in @[@"role", @"subrole", @"label"])
                if (node[key] && node[key] != [NSNull null]) record[key] = node[key];
            if (node[@"frame"]) record[@"extents"] = node[@"frame"];
            _records[ref] = PortholeMirrorHeld(record);
            [_provisional addObject:ref];
        }
        _children[ref] = kids;
    }
    for (NSString *ref in [_children allKeys])
        if ([_provisional containsObject:ref] || [ref isEqualToString:windowRef])
            for (NSString *kid in _children[ref]) { _parent[kid] = ref; _window[kid] = windowRef; }
    for (NSString *ref in byRef) [self placeEscapee:[ref isEqualToString:rootRef] ? windowRef : ref];
    [self report:windowRef what:@"children"];
}

// The window's saved structure turned out gone (or the service couldn't say): what was saved goes,
// and the window answers from the app from now on.
- (void)unsave:(NSString *)window {
    _shape++;
    NSArray *kids = [[_children[window] retain] autorelease];
    BOOL allSaved = YES;
    for (NSString *kid in kids) {
        if ([_provisional containsObject:kid]) [self remove:kid report:YES];
        else allSaved = NO;
    }
    if (allSaved && ![self holdsLiveChildren:window]) [_children removeObjectForKey:window];
    if ([_provisional containsObject:window]) {
        [_provisional removeObject:window];
        [_records removeObjectForKey:window];
    }
    [self report:window what:@"children"];
}

// Whether `ref`'s list came from a subtree reply, which lists only what is showing and holds the
// rest apart in _hidden. A confirm lists every child, showing or not, so it never replaces one.
- (BOOL)holdsLiveChildren:(NSString *)ref {
    return _hidden[ref] != nil;
}

- (BOOL)isProvisional:(NSString *)ref {
    return [_provisional containsObject:[self liveRefFor:ref]];
}

// A saved node of the event's window confirmed live under its ref, or gone.
- (void)confirm:(NSDictionary *)event {
    NSString *path = PortholeMirrorString(event[@"path"]), *of = PortholeMirrorString(event[@"window"]);
    if (!path || !of) return;
    _shape++;
    NSString *saved = PortholeMirrorSavedRef(of, path);
    NSString *ref = PortholeMirrorString(event[@"ref"]);
    NSDictionary *record = PortholeMirrorDictionary(event[@"record"]);
    NSString *window = _live[saved];
    if (window && ![_roots containsObject:window]) return;   // confirmed already
    if (window) {   // the window's own root
        if (![self knows:window]) return;
        if (!ref || !record) { [self unsave:window]; return; }
        [self store:record as:window];
        if (PortholeMirrorArray(record[@"children"]) && ![self holdsLiveChildren:window])
            [self setChildren:record[@"children"] of:window];
        return;
    }
    if (![_provisional containsObject:saved]) return;
    if (!ref || !record) { [self remove:saved report:YES]; return; }
    NSString *parent = PortholeMirrorString(record[@"parent"]) ?: _parent[saved];
    window = [[(_window[saved] ?: _window[parent]) retain] autorelease];   // _window[saved] goes below
    NSDictionary *old = [[_records[saved] retain] autorelease];
    NSArray *kids = [[_children[saved] retain] autorelease];
    NSString *savedParent = [[_parent[saved] retain] autorelease];
    for (NSString *kid in kids) if ([_parent[kid] isEqual:saved]) _parent[kid] = ref;
    [_records removeObjectForKey:saved];
    [_children removeObjectForKey:saved];
    [_parent removeObjectForKey:saved];
    [_window removeObjectForKey:saved];
    [_escapees removeObject:saved];
    [_provisional removeObject:saved];
    _live[saved] = ref;
    // Where its parent's list still names it by its saved ref, it now has its live one; placed under
    // another parent, it leaves that list, reported changed (so what was kept of it goes).
    NSString *placed = parent && [self knows:parent] ? parent : savedParent;
    NSMutableArray *list = savedParent ? [[_children[savedParent] mutableCopy] autorelease] : nil;
    NSUInteger at = list ? [list indexOfObject:saved] : NSNotFound;
    BOOL left = NO;
    if (at != NSNotFound) {
        left = ![placed isEqual:savedParent];
        if (left || [list containsObject:ref]) [list removeObjectAtIndex:at];
        else [list replaceObjectAtIndex:at withObject:ref];
        _children[savedParent] = list;
    }
    if (placed) _parent[ref] = placed;
    if (window) _window[ref] = window;
    [self report:saved what:@"confirmed"];   // before its changes, so they reach it under its live ref
    if (left) [self report:savedParent what:@"children"];
    if (old && !_records[ref]) _records[ref] = old;   // what readers saw, unless the live one came first
    [self store:record as:ref];
    [self placeEscapeesAt:ref];
    NSArray *live = PortholeMirrorArray(record[@"children"]);
    if ([self holdsLiveChildren:ref]) return;   // the warm-up came first: its list stands
    if (live) [self setChildren:live of:ref];
    else if (kids) {
        _children[ref] = kids;
        [self placeEscapeesAt:ref];
    }
}

#pragma mark Events

// The connection to the service dropped and was dialed again (the client's "reset" event): what
// the app did in the gap was never told. Saved nodes are reported destroyed, so the actions their
// elements held are dropped, never sent. What the mirror held of the app stays, as it was: each
// window held is warmed again from the app under the same refs, and its lists are replaced as the
// app answers, never emptied meanwhile (in the seventh run a reconnect left the chat list out for
// four minutes). Every list held is asked again once, by the warm-up or a reader's question,
// whichever comes first, so what the app added or let go of in the gap shows (review9 I2).
// Replies still on the way are dropped, and the focus is asked for again.
- (void)reset {
    _shape++;
    NSArray *windows = [_roots allObjects];
    for (NSString *ref in [_provisional allObjects]) {
        if ([_roots containsObject:ref]) {   // a window's saved root: the window stays, unconfirmed
            [_provisional removeObject:ref];
            continue;
        }
        if ([self knows:ref]) [self remove:ref report:YES];
        else [self report:ref what:@"destroyed"];
    }
    for (NSMutableDictionary *held in @[_live, _inflight, _warmBudget, _warmQueue, _warmAt, _boxes, _askedAt,
                                        _hitWanted, _hits, _graves, _frameQueue])
        [held removeAllObjects];
    for (NSMutableSet *held in @[_again, _asked, _tell, _stale, _warmed])
        [held removeAllObjects];
    [_unrefreshed setSet:[NSSet setWithArray:[_children allKeys]]];
    for (NSString *window in windows) [self warmWindow:window];
    [self fetch:@"focus:" body:@{@"op": @"focus"} handle:^(NSDictionary *reply) {
        NSDictionary *element = PortholeMirrorDictionary(reply[@"element"]);
        NSString *ref = PortholeMirrorString(element[@"ref"]);
        if (ref && ![_focusedRef isEqual:ref]) [self focusOn:ref record:element];
    }];
}

- (void)applyEvent:(NSDictionary *)event {
    NSString *kind = PortholeMirrorString(event[@"event"]);
    NSString *ref = PortholeMirrorString(event[@"ref"]);
    if ([kind isEqualToString:@"reset"]) { [self reset]; return; }
    if ([kind isEqualToString:@"confirm"]) { [self confirm:event]; return; }
    if (!ref) return;
    if ([@[@"focus", @"caret", @"text", @"name"] containsObject:kind]) {
        if ([kind isEqualToString:@"focus"]) [self focusOn:ref record:event];
        else if ([self knows:ref]) {
            if ([kind isEqualToString:@"text"]) [_boxes removeObjectForKey:ref];   // the text moved
            [self store:event as:ref];
            if ([_focusedRef isEqual:ref] && ![kind isEqualToString:@"name"] && [self isRead:[self windowOf:ref]])
                [self fetchAroundCaret:ref];   // else a question fetches what it misses
        }
    } else if ([kind isEqualToString:@"children"]) {
        if (_children[ref] && ![_provisional containsObject:ref]) [self refetchBelow:ref];
    } else if ([kind isEqualToString:@"state"]) {
        [self state:PortholeMirrorString(event[@"state"]) of:ref on:[event[@"on"] boolValue]];
    } else if ([kind isEqualToString:@"window"]) {
        if (![event[@"opened"] boolValue] && [_roots containsObject:ref]) [self dropWindow:ref report:YES];
    }
}

// Focus is held even off every held tree (a popup, a row past the warm-up), but only while it
// lasts: then it goes, unless it has joined a tree meanwhile. Its ancestry places it in a window,
// whose frame refreshes it joins and with which it goes.
- (void)focusOn:(NSString *)ref record:(NSDictionary *)event {
    // What focus leaves off the tree goes from its top, which may be above it (focus passed from an
    // outside node to one of its children), unless focus is still somewhere under that top.
    NSString *was = _focusedRef ? [[[self topOf:_focusedRef] retain] autorelease] : nil;
    if (was && ![_roots containsObject:was] && ![[self topOf:ref] isEqual:was])
        [self remove:was report:YES];   // so the element made for it goes too
    [self store:event as:ref];
    [_focusedRef release];
    _focusedRef = [ref copy];
    if (![self inTree:ref] && !_window[ref]) [self locate:ref];
    [self report:ref what:@"focus"];
    NSDictionary *record = _records[ref];
    if (PortholeMirrorIsText(record) && !PortholeIsSecure(record)) {
        if (!PortholeMirrorString(record[@"value"])) [self fetchText:ref];   // the event carries it
        [self fetchAroundCaret:ref];
    }
}

- (void)locate:(NSString *)ref {
    [self fetch:[@"focus:" stringByAppendingString:ref] body:@{@"op": @"focus"} handle:^(NSDictionary *reply) {
        NSDictionary *element = PortholeMirrorDictionary(reply[@"element"]);
        if (![element[@"ref"] isEqual:ref] || ![_focusedRef isEqual:ref] || [self inTree:ref]) return;
        for (id ancestor in PortholeMirrorArray(reply[@"ancestors"])) {
            NSString *window = _window[PortholeMirrorString(PortholeMirrorDictionary(ancestor)[@"ref"]) ?: @""];
            if (window) { _window[ref] = window; return; }
        }
    }];
}

- (void)state:(NSString *)state of:(NSString *)ref on:(BOOL)on {
    if (!state) return;
    if ([state isEqualToString:@"showing"]) {   // its parent's list changed
        NSString *parent = _parent[ref] ?: _hiddenParent[ref];
        if (parent && _children[parent]) [self refetchBelow:parent];
        return;
    }
    NSDictionary *record = _records[ref];
    NSArray *had = PortholeMirrorArray(record[@"states"]);
    if (!had) return;   // a record without states (saved structure) gets none made up: it would read dimmed
    NSMutableArray *states = [NSMutableArray arrayWithArray:had];
    if (on == [states containsObject:state]) return;
    if (on) [states addObject:state]; else [states removeObject:state];
    NSMutableDictionary *updated = [[record mutableCopy] autorelease];
    updated[@"states"] = states;
    _records[ref] = updated;
    _shape++;
    if (![state isEqualToString:@"focused"]) [self report:ref what:@"state"];
    if ([state isEqualToString:@"selected"] || [state isEqualToString:@"checked"]) [self report:ref what:@"selected"];
}

#pragma mark Text

- (NSString *)textOf:(NSString *)ref {
    ref = [self liveRefFor:ref];
    NSDictionary *record = _records[ref];
    if (!PortholeMirrorIsText(record) || PortholeIsSecure(record)) return nil;
    [self asked:ref];
    NSString *text = PortholeMirrorString(record[@"value"]);
    if (!text) {
        [_tell addObject:[@"text:" stringByAppendingString:ref]];
        [self fetchText:ref];
    }
    return text;
}

// The node's whole text, into its record's value.
- (void)fetchText:(NSString *)ref {
    NSDictionary *record = _records[ref];
    if (PortholeIsSecure(record) || [ref hasPrefix:@"p:"]) return;
    NSString *key = [@"text:" stringByAppendingString:ref];
    [self fetch:key body:@{@"op": @"text", @"ref": ref, @"start": @0, @"end": record[@"length"]}
         handle:^(NSDictionary *reply) {
        NSDictionary *held = _records[ref];
        NSString *text = PortholeMirrorString(reply[@"text"]);
        BOOL tell = [_tell containsObject:key];
        [_tell removeObject:key];
        if (!text || !held || PortholeIsSecure(held)) return;
        if (![held[@"value"] isEqual:text]) {
            NSMutableDictionary *updated = [[held mutableCopy] autorelease];
            updated[@"value"] = text;
            _records[ref] = updated;
            [self report:ref what:@"value"];
        }
        if (tell) [self report:ref what:@"arrived"];
    }];
}

// The boxes of the characters either side of the caret, those not held already.
- (void)fetchAroundCaret:(NSString *)ref {
    NSDictionary *record = _records[ref];
    NSNumber *caret = PortholeMirrorNumber(record[@"caret"]);
    NSInteger length = [PortholeMirrorNumber(record[@"length"]) integerValue];
    if (!caret || !PortholeMirrorIsText(record)) return;
    for (NSInteger at = caret.integerValue - 1; at <= caret.integerValue; at++) {
        NSRect box;
        if (at >= 0 && at < length && ![self heldBox:ref from:(NSUInteger)at to:(NSUInteger)at + 1 box:&box])
            [self fetchBox:ref from:(NSUInteger)at to:(NSUInteger)at + 1 tell:NO];
    }
}

- (void)fetchBox:(NSString *)ref from:(NSUInteger)start to:(NSUInteger)end tell:(BOOL)tell {
    if ([ref hasPrefix:@"p:"]) return;
    NSString *range = [NSString stringWithFormat:@"%lu:%lu", (unsigned long)start, (unsigned long)end];
    NSString *key = [NSString stringWithFormat:@"range:%@:%@", range, ref];
    if (tell) [_tell addObject:key];
    [self fetch:key body:@{@"op": @"range_extents", @"ref": ref, @"start": @(start), @"end": @(end)}
         handle:^(NSDictionary *reply) {
        BOOL told = [_tell containsObject:key];
        [_tell removeObject:key];
        NSRect rect;
        if (!_records[ref] || !PortholeMirrorRect(reply[@"extents"], &rect)) return;
        NSMutableDictionary *boxes = _boxes[ref];
        if (!boxes) _boxes[ref] = boxes = [NSMutableDictionary dictionary];
        boxes[range] = reply[@"extents"];
        // Told, so a reader asks again; but not on the focused text, whose caret and text events
        // say what is news there: a second selection change with the caret where it was, after a
        // keystroke, isn't a keystroke (N4: VoiceOver spoke the word so far, not the character).
        if (told && ![ref isEqual:_focusedRef]) [self report:ref what:@"arrived"];
    }];
}

// A range's box from what is held: the range itself, or each of its characters; an empty range
// is the edge of the character after it (or before it, at the end).
- (BOOL)heldBox:(NSString *)ref from:(NSUInteger)start to:(NSUInteger)end box:(NSRect *)box {
    NSDictionary *boxes = _boxes[ref];
    NSString *(^key)(NSUInteger, NSUInteger) = ^NSString *(NSUInteger s, NSUInteger e) {
        return [NSString stringWithFormat:@"%lu:%lu", (unsigned long)s, (unsigned long)e];
    };
    if (!boxes) return NO;
    if (PortholeMirrorRect(boxes[key(start, end)], box)) return YES;
    NSRect r;
    if (start == end) {
        if (PortholeMirrorRect(boxes[key(start, start + 1)], &r)) { *box = NSMakeRect(NSMinX(r), NSMinY(r), 0, NSHeight(r)); return YES; }
        if (start && PortholeMirrorRect(boxes[key(start - 1, start)], &r)) { *box = NSMakeRect(NSMaxX(r), NSMinY(r), 0, NSHeight(r)); return YES; }
        return NO;
    }
    if (end - start > PortholeMirrorMaxJoined) return NO;
    NSRect joined = NSZeroRect;
    for (NSUInteger at = start; at < end; at++) {
        if (!PortholeMirrorRect(boxes[key(at, at + 1)], &r)) return NO;
        joined = at == start ? r : NSUnionRect(joined, r);
    }
    *box = joined;
    return YES;
}

- (BOOL)boxOfText:(NSString *)ref from:(NSUInteger)start to:(NSUInteger)end box:(NSRect *)box {
    ref = [self liveRefFor:ref];
    if (!PortholeMirrorIsText(_records[ref]) || end < start) return NO;
    [self asked:ref];
    if ([self heldBox:ref from:start to:end box:box]) return YES;
    [self fetchBox:ref from:start to:end tell:YES];
    return NO;
}

- (NSUInteger)offsetInText:(NSString *)ref atRootPoint:(NSPoint)point {
    ref = [self liveRefFor:ref];
    if (!PortholeMirrorIsText(_records[ref]) || [ref hasPrefix:@"p:"]) return NSNotFound;
    [self asked:ref];
    NSDictionary *boxes = _boxes[ref];
    for (NSString *range in boxes) {
        NSArray *ends = [range componentsSeparatedByString:@":"];
        NSRect r;
        if ([ends[1] integerValue] == [ends[0] integerValue] + 1 && PortholeMirrorRect(boxes[range], &r) &&
            point.x >= NSMinX(r) && point.x < NSMaxX(r) && point.y >= NSMinY(r) && point.y < NSMaxY(r))
            return (NSUInteger)[ends[0] integerValue];
    }
    // Ask which character it is, then for that character's box, and tell when it is held.
    [self fetch:[@"offset:" stringByAppendingString:ref] body:@{@"op": @"offset_at", @"ref": ref, @"x": @(point.x), @"y": @(point.y)}
         handle:^(NSDictionary *reply) {
        NSNumber *offset = PortholeMirrorNumber(reply[@"offset"]);
        if (offset && offset.integerValue >= 0 && _records[ref])
            [self fetchBox:ref from:offset.unsignedIntegerValue to:offset.unsignedIntegerValue + 1 tell:YES];
    }];
    return NSNotFound;
}

#pragma mark Frames

- (void)refreshFramesOfWindow:(NSString *)windowRef {
    NSString *window = [self liveRefFor:windowRef];
    if (![_roots containsObject:window]) return;
    NSString *key = [@"extents:" stringByAppendingString:window];
    if (_inflight[key]) { [_again addObject:key]; return; }
    NSArray *matter = [self framesThatMatterIn:window];
    NSArray *refs = [matter subarrayWithRange:NSMakeRange(0, MIN(matter.count, PortholeMirrorRefreshLimit))];
    // Round robin: those asked now go to the back, so the next refresh asks the rest first.
    NSMutableOrderedSet *order = _frameQueue[window];
    [order removeObjectsInArray:refs];
    [order addObjectsFromArray:refs];
    if (!refs.count) return;
    _lastRefresh = [self now];
    [self fetch:key body:@{@"op": @"extents", @"refs": refs} handle:^(NSDictionary *reply) {
        NSDictionary *extents = PortholeMirrorDictionary(reply[@"extents"]);
        // Gone: it goes, and is never asked again. Late: its frame stays as held, asked next time.
        for (NSString *ref in PortholeMirrorArray(reply[@"gone"]))
            if (PortholeMirrorString(ref)) [self bury:ref];
        // A list in the window whose last fetch was late: asked again.
        for (NSString *ref in [_doubted allObjects])
            if ([_window[ref] isEqual:window] || [ref isEqual:window])
                [self fetchBelow:ref limit:PortholeMirrorFetchLimit warming:nil];
        // null: there, without a box.
        BOOL moved = NO;
        for (NSString *ref in extents) {
            NSArray *box = PortholeMirrorArray(extents[ref]);
            NSDictionary *record = _records[ref];
            if (!box || !record || [record[@"extents"] isEqual:box]) continue;
            NSMutableDictionary *updated = [[record mutableCopy] autorelease];
            updated[@"extents"] = box;
            _records[ref] = updated;
            [_boxes removeObjectForKey:ref];
            moved = YES;
            _shape++;
            [self placeEscapeesAt:ref];
        }
        if (moved) [self report:window what:@"frame"];   // once: readers re-read the window
        if ([_again containsObject:key]) {
            [_again removeObject:key];
            [self refreshFramesOfWindow:window];
        }
    }];
}

// Whether a held node is one a reader is shown nothing of (its element is ignored, see
// PortholeAccessibilityElement's isPointless): a group with nothing to say, or a part inside an
// editable region that doesn't take focus. Its frame matters only where something below it is shown.
- (BOOL)saysNothing:(NSString *)ref {
    NSDictionary *record = _records[ref];
    NSArray *states = PortholeMirrorArray(record[@"states"]) ?: @[];
    BOOL focusable = [states containsObject:@"focusable"] || [states containsObject:@"focused"];
    if (!focusable && ![_roots containsObject:ref]) {
        NSString *up = ref;
        for (NSUInteger depth = 0; depth < 8 && (up = _parent[up]); depth++)
            if ([PortholeMirrorArray(_records[up][@"states"]) containsObject:@"editable"]) return YES;
    }
    if (![record[@"role"] isEqual:@"AXGroup"] || [_roots containsObject:ref] || focusable) return NO;
    if (PortholeMirrorString(record[@"label"]).length || PortholeMirrorString(record[@"description"]).length ||
        PortholeMirrorArray(record[@"actions"]).count || PortholeMirrorIsText(record))
        return NO;
    return ![@[@"table", @"list", @"list box", @"list item", @"tree", @"tree table", @"tree item", @"table cell",
               @"table row"] containsObject:record[@"atspi_role"] ?: @""];
}

// The window's held, showing nodes whose frames matter now: those a reader is shown, and those
// holding one or what isn't held yet (a hit descends through their frames, and asks for what is
// below them: review9 I4); and a focused node off the tree. In the window's refresh order: new
// ones breadth first, after those already in it.
- (NSArray *)framesThatMatterIn:(NSString *)window {
    NSMutableArray *walked = [NSMutableArray array], *queue = [NSMutableArray arrayWithObject:window];
    NSString *off = _focusedRef ? [self topOf:_focusedRef] : nil;   // a focused node off the tree
    if (off && ![off isEqual:window] && [_window[off] isEqual:window] && ![self inTree:off]) [queue addObject:off];
    NSMutableSet *seen = [NSMutableSet set];
    while (queue.count) {
        NSString *ref = [[queue[0] retain] autorelease];
        [queue removeObjectAtIndex:0];
        if (!_records[ref] || ![self isShowing:ref] || [seen containsObject:ref]) continue;
        [seen addObject:ref];
        [walked addObject:ref];
        [queue addObjectsFromArray:_children[ref] ?: @[]];
    }
    NSMutableSet *matter = [NSMutableSet set];
    for (NSString *ref in [walked reverseObjectEnumerator]) {   // children before their parents
        if ([ref hasPrefix:@"p:"]) continue;
        BOOL shown = ![self saysNothing:ref] || !_children[ref];
        for (NSString *kid in _children[ref]) if ((shown = shown || !_records[kid] || [matter containsObject:kid])) break;
        if (shown) [matter addObject:ref];
    }
    NSMutableOrderedSet *order = _frameQueue[window];
    if (!order) _frameQueue[window] = order = [NSMutableOrderedSet orderedSet];
    for (NSString *ref in [NSArray arrayWithArray:[order array]]) if (![matter containsObject:ref]) [order removeObject:ref];
    for (NSString *ref in walked) if ([matter containsObject:ref]) [order addObject:ref];   // new ones at the back
    return [NSArray arrayWithArray:[order array]];
}

- (void)tick {
    _tickScheduled = NO;
    NSTimeInterval now = [self now];
    if (now - _lastAsked > PortholeMirrorAskingFor) { [_asked removeAllObjects]; return; }
    if (now - _lastRefresh < PortholeMirrorRefreshEvery) {   // a refresh just went: the next one later
        _tickScheduled = YES;
        [self performSelector:@selector(tick) withObject:nil
                   afterDelay:PortholeMirrorRefreshEvery - (now - _lastRefresh)];
        return;
    }
    NSArray *windows = [_asked allObjects];
    [_asked removeAllObjects];
    for (NSString *window in windows) [self refreshFramesOfWindow:window];
}

@end
