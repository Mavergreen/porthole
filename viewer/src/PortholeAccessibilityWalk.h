#import "PortholeAccessibilityReader.h"
#include <signal.h>

// The reader's VoiceOver walk (porthole-a11y-reader walk, `porthole check-a11y --walk`): real
// VoiceOver moved through a Porthole window a step at a time, as a person moves it, and what it asked
// the window at each step, from the window's question log (PortholeAccessibilitySnapshot.h).
// VoiceOver's spoken phrase is only ever measured: its length, and whether it was empty.

// What the walk drives VoiceOver and the Mac through. PortholeWalkerSystem() is the real one; a test
// fakes it.
@protocol PortholeVoiceOverDriving <NSObject>
// Whether the screen is locked, or this session isn't the one at it.
- (BOOL)screenLocked;
// VoiceOver's own preference: VoiceOver Utility › General › Allow VoiceOver to be controlled with
// AppleScript.
- (BOOL)appleScriptAllowed;
- (BOOL)voiceOverRunning;
// Starts or quits VoiceOver, and waits a while until it has: whether it did.
- (BOOL)setVoiceOverRunning:(BOOL)running;
// VoiceOver's "Keyboard focus follows VoiceOver cursor" preference as stored, nil where unset; and
// setting it (nil unsets it). VoiceOver reads it when it starts.
- (id)followsFocus;
- (BOOL)setFollowsFocus:(id)value;
// The frontmost app's pid, and bringing an app (by pid) to the front.
- (NSNumber *)frontmost;
- (void)activate:(NSNumber *)pid;
// Runs an AppleScript: its result, or nil when it failed or ran past its own timeout.
- (NSAppleEventDescriptor *)run:(NSString *)source;
// Milliseconds of CPU `pid` has used.
- (double)cpuMillisecondsOf:(pid_t)pid;
@end

id<PortholeVoiceOverDriving> PortholeWalkerSystem(void);

// The AppleScripts the walk runs, each guarded by `with timeout of 20 seconds`: one step (VoiceOver's
// cursor moved right, nothing else: observing never performs an action, types or interacts), and a
// look at where the cursor is ({length of the last phrase, bounds of the cursor}).
extern NSString *const PortholeWalkMoveScript;
extern NSString *const PortholeWalkLookScript;

// The ref of the element the VoiceOver cursor is on, from its bounds (top left, as the AX API's
// frames): among `placed` ({"ref", "frame": [x, y, w, h], "depth"}), the deepest whose frame is the
// bounds (within a point), else the smallest whose frame holds the bounds' centre; else nil.
NSString *PortholeWalkRefAt(NSArray *placed, NSRect bounds);

// Walks `app` (process `pid`) with VoiceOver: {"steps": [{"n", "phrase_length", "empty", "ref",
// "questions": [question log entries], "cpu_ms"}], "restored": bool}.
//
// Refuses, changing nothing, when the screen is locked or VoiceOver may not be controlled with
// AppleScript: nil, and *refusal says so in one sentence. nil with no refusal: `app` has no Porthole
// window. Otherwise: reads where each element is (the outside snapshot); sets every window's check
// mode to "off" then `mode` (a fresh question log); saves VoiceOver's running state and its
// keyboard-focus-follows-cursor preference; turns VoiceOver on with that preference off; brings the
// app to the front; then moves VoiceOver's cursor right, at most `maxSteps` times, or 10 minutes, or
// until it stops moving. A step's questions are the log's entries from its move until the next one.
// Then, however it ends (an exception, which goes on up after, or SIGINT, SIGTERM or SIGHUP, which
// stop it after the step under way and are given back in *signalled), VoiceOver, the preference and
// the frontmost app are put back as they were; "restored" says whether they were.
NSDictionary *PortholeReaderWalk(id app, pid_t pid, id<PortholeReaderAsking> asker, id<PortholeVoiceOverDriving> system,
                                 NSString *mode, NSUInteger maxSteps, NSString **refusal, int *signalled);
