#import "PortholeAccessibilityReader.h"
#include <signal.h>

// The reader's VoiceOver walk (porthole-a11y-reader walk, `porthole check-a11y --walk`): real
// VoiceOver moved through a Porthole window a step at a time, as a person moves it, and what it asked
// the window at each step, from the window's question log (PortholeAccessibilitySnapshot.h).
// VoiceOver's spoken phrase is only ever measured, inside AppleScript: its length, and whether it is
// a new one.

// What the walk drives VoiceOver and the Mac through. PortholeWalkerSystem() is the real one; a test
// fakes it.
@protocol PortholeVoiceOverDriving <NSObject>
// Whether the screen is locked, or this session isn't the one at it.
- (BOOL)screenLocked;
// VoiceOver's own preference: VoiceOver Utility › General › Allow VoiceOver to be controlled with
// AppleScript.
- (BOOL)appleScriptAllowed;
- (BOOL)voiceOverRunning;
// Starts or quits VoiceOver, giving each AppleScript and each wait at most `seconds`: whether it did.
// Started means running and finished launching; it is sent no AppleScript (the walk leaves it to
// settle first, then probes it: PortholeWalkVoiceOverSettle). A start the walk makes gives up early on
// SIGINT, SIGTERM or SIGHUP (one that puts VoiceOver back doesn't).
- (BOOL)setVoiceOverRunning:(BOOL)running within:(NSTimeInterval)seconds;
// VoiceOver's "Keyboard focus follows VoiceOver cursor" preference as stored, nil where unset; and
// setting it (nil unsets it). VoiceOver reads it when it starts.
- (id)followsFocus;
- (BOOL)setFollowsFocus:(id)value;
// The frontmost app's pid, and bringing an app (by pid) to the front.
- (NSNumber *)frontmost;
- (void)activate:(NSNumber *)pid;
// Runs an AppleScript: its result, or nil when it failed, and then *error (when given) is its error
// number: PortholeWalkTimedOut when an AppleEvent ran past its timeout.
- (NSAppleEventDescriptor *)run:(NSString *)source error:(NSInteger *)error;
// Calls `handler` (lower case) with `arguments` (numbers and strings) in the AppleScript `source`,
// compiled once and kept, so that its properties last from one call to the next: its result, or nil
// and *error as run:error:. forget: lets it go, and its properties with it.
- (NSAppleEventDescriptor *)call:(NSString *)handler of:(NSString *)source with:(NSArray *)arguments error:(NSInteger *)error;
- (void)forget:(NSString *)source;
// Milliseconds of CPU `pid` has used.
- (double)cpuMillisecondsOf:(pid_t)pid;
@end

id<PortholeVoiceOverDriving> PortholeWalkerSystem(void);

// The AppleScripts the walk runs, each guarded by `with timeout of 20 seconds`: VoiceOver's cursor
// moved right, into the item it is on (interacting with it) and out of it again; and the look, a
// handler look(secs) guarded by `with timeout of secs seconds` and kept compiled for the walk
// (call:of:with:error:): {length of VoiceOver's last phrase, whether VoiceOver said anything since the
// look before, bounds of the cursor}, after which it has VoiceOver output an invisible marker as its
// last phrase. The phrase itself never leaves the AppleScript. Interacting moves only VoiceOver's cursor: with keyboard focus
// not following it, the app's focus and state are untouched (ruling for Task 7). Observing never
// performs an action, clicks, selects or types.
extern NSString *const PortholeWalkMoveScript;
extern NSString *const PortholeWalkIntoScript;
extern NSString *const PortholeWalkOutScript;
extern NSString *const PortholeWalkLookScript;
extern NSString *const PortholeWalkPerformScript;
extern NSString *const PortholeWalkShiftReturnScript;
extern NSString *const PortholeWalkLeftScript;
extern NSString *const PortholeWalkRightScript;
extern NSString *const PortholeWalkTabScript;
extern NSString *const PortholeWalkCloseMenuScript;
// The menu a walk told to stop left open, closed with a short timeout of its own
// (PortholeWalkCloseMenuWithin), as part of putting things back.
extern NSString *const PortholeWalkCloseMenuNowScript;
extern const NSTimeInterval PortholeWalkCloseMenuWithin;
// Whether VoiceOver answers its AppleScript at all, with a short timeout of its own (2 s) so that it
// may be asked again and again while VoiceOver settles.
extern NSString *const PortholeWalkProbeScript;
NSString *PortholeWalkKeystrokeScript(NSString *character);

// An AppleEvent's "timed out" error number (errAETimeout); how long the walk's AppleScripts give
// VoiceOver, and how long a look that timed out is given when asked again, after a pause.
extern const NSInteger PortholeWalkTimedOut;
extern const NSTimeInterval PortholeWalkAnswerWithin, PortholeWalkSlowAnswerWithin, PortholeWalkSlowPause;
// How long a look waits for VoiceOver to say something, its last phrase still the marker the look
// before left, in milliseconds: after a keystroke longer than after anything else. A step that says
// nothing costs this long. Then the marker is output and waited for, up to PortholeWalkMarkerWait.
extern const NSInteger PortholeWalkSettleSpeech, PortholeWalkSettleKeystroke;
extern const NSTimeInterval PortholeWalkMarkerWait;
// Each step of quitting VoiceOver, or of putting the user's own back.
extern const NSTimeInterval PortholeWalkRestoreStep;

// How long a walk told to stop (SIGINT, SIGTERM, SIGHUP) may take to end, VoiceOver put back, at
// worst: the AppleScript under way (a slow look asked again: 2 s, then 60 s, with its settle and the
// marker's wait), a menu left open closed (2 s), quitting VoiceOver (5 s to ask, 5 s to wait, 2 s more
// after SIGTERM), starting the user's own again (5 s to start, 5 s to finish launching), with a
// margin. `porthole check-a11y` waits this long before killing the reader (bin/porthole's _cgrace,
// in 0.2 s ticks: tests/test_check_a11y.bats keeps the two equal).
extern const NSTimeInterval PortholeWalkStopWithin;

// A VoiceOver just launched times out every AppleEvent sent before it has settled, for long after
// (seen on 10.9: 18 s and more, whatever each one's timeout), but answers at once when first asked
// PortholeWalkVoiceOverSettle seconds after it finished launching. A walk that starts it waits that
// long before its first probe, then probes until PortholeWalkVoiceOverStart has passed since it
// asked for it to start.
extern const NSTimeInterval PortholeWalkVoiceOverSettle, PortholeWalkVoiceOverStart;

// Why the walk won't take the screen (it is locked, or VoiceOver may not be controlled with
// AppleScript), in one sentence; nil when it may.
NSString *PortholeWalkRefusal(id<PortholeVoiceOverDriving> system);

// The element the VoiceOver cursor is on, from its bounds (top left, as the AX API's frames): among
// `placed` ({"ref", "frame": [x, y, w, h], "path": "<window>:<path>", "role", "kids"}) below `within`
// (the item VoiceOver is interacting with; nil: anywhere), the shallowest whose frame is the bounds
// (within a point), else the smallest whose frame holds the bounds' centre; else nil.
NSDictionary *PortholeWalkPlaceAt(NSArray *placed, NSRect bounds, NSDictionary *within);

// Walks `app` (process `pid`) with VoiceOver: {"steps": [{"n", "phrase_length", "empty", "new_phrase",
// "slow", "ref", "questions": [question log entries], "cpu_ms"}], "restored": bool}, and "ended" when
// VoiceOver cut it short: "voiceover-didnt-start" (it never answered once started),
// "voiceover-stopped-answering" (a look it didn't answer twice, or any other AppleScript it didn't
// answer but by timing out, or its process gone) or, acting, "lost-the-front" (the app couldn't be
// brought to the front before a keystroke, Tab or Escape, which would have gone to another app); the
// vocabulary's walk_endings.
//
// new_phrase: VoiceOver said something since the look before, its last phrase no longer the marker
// that look left (the walk also looks, for no step, after what VoiceOver says between steps: on coming
// to the app; out of an item; at a field focused; at the app brought back for Tab; before each menu is
// opened). A step that said exactly what the one before said (an arrow over the character just typed)
// is a new phrase all the same; one that said nothing is not. phrase_length is the new phrase's
// length, 0 with none; empty is phrase_length 0.
// A look waits for late speech (PortholeWalkSettleSpeech, PortholeWalkSettleKeystroke). One whose
// marker VoiceOver never took leaves the next look unsure what was said since: that step is slow.
// slow: an AppleScript of the step ran past its 20 s. A look that did is asked again after
// PortholeWalkSlowPause, given PortholeWalkSlowAnswerWithin; a move, press, keystroke or Tab that did
// is not sent again (it was delivered, only its answer was late: again would move or type twice), and
// the look after it waits for it.
//
// Refuses, changing nothing, as PortholeWalkRefusal does: nil, and *refusal says why. nil with no
// refusal: `app` has no Porthole window. Otherwise: reads where each element is (the outside
// snapshot); sets every window's check mode to "off" then `mode` (a fresh question log); saves
// VoiceOver's running state and its keyboard-focus-follows-cursor preference; turns VoiceOver on with
// that preference off; brings the app to the front; then walks depth first: moves VoiceOver's cursor
// right, into each container it lands on (group, scroll area, web area, table, list, outline) that
// has anything in it, and at the end of a row out again and on right; until the top row is done,
// `maxSteps` steps (a move that lands somewhere new), or 10 minutes. A step's questions are the log's
// entries from its move until the next move. However it ends (an exception, which goes on up after,
// or SIGINT, SIGTERM or SIGHUP, which stop it within the AppleScript under way and are given back in
// *signalled, the log then left unread), the preference is put back first, then VoiceOver, then the
// preference again (VoiceOver may save its own on quitting), then the frontmost app, each step
// bounded (PortholeWalkStopWithin); "restored" says whether all are as they were.
NSDictionary *PortholeReaderWalk(id app, pid_t pid, id<PortholeReaderAsking> asker, id<PortholeVoiceOverDriving> system,
                                 NSString *mode, NSUInteger maxSteps, NSString **refusal, int *signalled);
