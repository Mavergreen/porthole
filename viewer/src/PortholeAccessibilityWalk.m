#import "PortholeAccessibilityWalk.h"
#import "PortholeAccessibilityReduction.h"
#import <ApplicationServices/ApplicationServices.h>
#import <Carbon/Carbon.h>
#include <libproc.h>
#include <mach/mach_time.h>
#include <math.h>

// The longest a walk goes on (the window's check mode lasts 10 minutes from when it was last set,
// and the walk sets it again every minute).
static const NSTimeInterval PortholeWalkLimit = 600, PortholeWalkModeEvery = 60;
// How long VoiceOver is given to settle on the app once it is in front, and to speak after a move.
static const NSTimeInterval PortholeWalkSettle = 1, PortholeWalkSpeak = 0.25;
// Each step of quitting VoiceOver, or of putting the user's own back; and how often a settling
// VoiceOver is probed.
const NSTimeInterval PortholeWalkRestoreStep = 5;
static const NSTimeInterval PortholeWalkProbeEvery = 0.5;
const NSTimeInterval PortholeWalkVoiceOverSettle = 5, PortholeWalkVoiceOverStart = 30;
const NSInteger PortholeWalkTimedOut = errAETimeout;
const NSTimeInterval PortholeWalkAnswerWithin = 20, PortholeWalkSlowAnswerWithin = 60, PortholeWalkSlowPause = 2;
const NSInteger PortholeWalkSettleSpeech = 1500, PortholeWalkSettleKeystroke = 2500;
const NSTimeInterval PortholeWalkMarkerWait = 2, PortholeWalkCloseMenuWithin = 2;
// 66.5 s (the AppleScript under way: a slow look's pause and its second asking, its settle and the
// marker's wait) + 2 s (a menu closed) + 12 s (quitting: 5 s, 5 s, 2 s) + 10 s (starting: 5 s to run,
// 5 s to finish launching) = 90.5 s, with a margin. A start the walk makes gives up on a signal.
const NSTimeInterval PortholeWalkStopWithin = 110;
// What VoiceOver interacts into, by AX role.
static NSString *const PortholeWalkContainers[] = {@"AXGroup", @"AXScrollArea", @"AXWebArea", @"AXTable", @"AXList", @"AXOutline"};

#define PORTHOLE_CURSOR_SCRIPT(what) \
    @"with timeout of 20 seconds\n  tell application \"VoiceOver\" to tell vo cursor to " what "\nend timeout\n"
#define PORTHOLE_EVENTS_SCRIPT(what) \
    @"with timeout of 20 seconds\n  tell application \"System Events\" to " what "\nend timeout\n"
NSString *const PortholeWalkMoveScript = PORTHOLE_CURSOR_SCRIPT("move right");
NSString *const PortholeWalkIntoScript = PORTHOLE_CURSOR_SCRIPT("move into item");
NSString *const PortholeWalkOutScript = PORTHOLE_CURSOR_SCRIPT("move out of item");
NSString *const PortholeWalkPerformScript = PORTHOLE_CURSOR_SCRIPT("perform action");
NSString *const PortholeWalkShiftReturnScript = PORTHOLE_EVENTS_SCRIPT("key code 36 using shift down");
NSString *const PortholeWalkLeftScript = PORTHOLE_EVENTS_SCRIPT("key code 123");
NSString *const PortholeWalkRightScript = PORTHOLE_EVENTS_SCRIPT("key code 124");
NSString *const PortholeWalkTabScript = PORTHOLE_EVENTS_SCRIPT("key code 48");
NSString *const PortholeWalkCloseMenuScript = PORTHOLE_EVENTS_SCRIPT("key code 53");
NSString *const PortholeWalkCloseMenuNowScript =
    @"with timeout of 2 seconds\n  tell application \"System Events\" to key code 53\nend timeout\n";
NSString *const PortholeWalkProbeScript =
    @"with timeout of 2 seconds\n  tell application \"VoiceOver\" to get bounds of vo cursor\nend timeout\n";

NSString *PortholeWalkKeystrokeScript(NSString *character) {
    return [NSString stringWithFormat:@"with timeout of 20 seconds\n"
                                       "  tell application \"System Events\" to keystroke \"%@\"\n"
                                       "end timeout\n", character ?: @""];
}
// The phrase is measured where it is: only its length comes back, and whether VoiceOver said anything
// since the look before. VoiceOver's last phrase stays what it last said when it says nothing, and an
// arrow over the character just typed says the same again, so comparing phrases can't tell the two
// apart. Instead each look, once it has read the phrase and the cursor's bounds, has VoiceOver output
// an invisible marker (U+200B: VoiceOver takes it as its last phrase, and says nothing; an empty
// string or U+FEFF it ignores); a phrase still the marker (or empty) at the next look is nothing said.
// VoiceOver may speak late (busy with a step that asked the app a great deal): while the phrase is
// still the marker, the look reads it again, every 0.05 s for up to `settle` milliseconds, so that
// late speech is this step's and not the next one's. VoiceOver takes the marker a moment later, so
// the look waits (up to 2 s) until it has: else it could land after the next step's phrase, and hide
// it. Whether it was taken comes back too: one never taken leaves the next look unsure.
// A timeout goes on up rather than being taken for an empty phrase.
NSString *const PortholeWalkLookScript =
    @"on look(secs, settle)\n"
     "  set started to current date\n"
     "  tell application \"VoiceOver\"\n"
     "    set waited to 0\n"
     "    repeat\n"
     "      with timeout of (my remaining(started, secs)) seconds\n"
     "        try\n"
     "          set p to content of last phrase\n"
     "        on error number n\n"
     "          if n is -1712 then error number n\n"
     "          set p to \"\"\n"
     "        end try\n"
     "      end timeout\n"
     "      if p is missing value then set p to \"\"\n"
     "      if not (p is \"\" or (length of p is 1 and id of p is 8203)) then exit repeat\n"
     "      if waited is greater than or equal to settle then exit repeat\n"
     "      delay 0.05\n"
     "      set waited to waited + 50\n"
     "    end repeat\n"
     "    with timeout of (my remaining(started, secs)) seconds\n"
     "      set b to bounds of vo cursor\n"
     "    end timeout\n"
     "    with timeout of (my remaining(started, secs)) seconds\n"
     "      output (character id 8203)\n"
     "    end timeout\n"
     "    set took to false\n"
     "    repeat 40 times\n"
     "      with timeout of (my remaining(started, secs)) seconds\n"
     "        try\n"
     "          set q to content of last phrase\n"
     "          if q is not missing value and length of q is 1 and id of q is 8203 then\n"
     "            set took to true\n"
     "            exit repeat\n"
     "          end if\n"
     "        on error number n\n"
     "          if n is -1712 then error number n\n"
     "        end try\n"
     "      end timeout\n"
     "      delay 0.05\n"
     "    end repeat\n"
     "  end tell\n"
     "  set changed to not (p is \"\" or (length of p is 1 and id of p is 8203))\n"
     "  return {length of p, changed, b, took}\n"
     "end look\n"
     // What is left of the look's secs, all its asking and waiting counted: none left is a timeout.
     "on remaining(started, secs)\n"
     "  set r to secs - ((current date) - started)\n"
     "  if r is less than 1 then error number -1712\n"
     "  return r\n"
     "end remaining\n";

// Set by SIGINT, SIGTERM or SIGHUP while a walk runs; and whether it is putting VoiceOver back (which
// a signal doesn't cut short).
static volatile sig_atomic_t PortholeWalkSignal;
static BOOL PortholeWalkRestoring;
// Whether the last look's marker went untaken (the next look can't be sure what was said since); and
// whether the act walk couldn't bring the app back to the front.
static BOOL PortholeWalkMarkerUntaken, PortholeWalkLostFront;

#pragma mark The Mac and VoiceOver, for real

static NSString *const PortholeVoiceOverApp = @"/System/Library/CoreServices/VoiceOver.app";
static NSString *const PortholeVoiceOverDomain = @"com.apple.VoiceOver4/default";
static NSString *const PortholeVoiceOverAppleScript = @"SCREnableAppleScript";
static NSString *const PortholeVoiceOverFollowsFocus = @"SCRConfigurationCursorTrackingVOToKB";

@interface PortholeWalkerSystemImpl : NSObject <PortholeVoiceOverDriving> {
    NSMutableDictionary *_kept;   // source -> its NSAppleScript, compiled
}
@end

@implementation PortholeWalkerSystemImpl
- (instancetype)init {
    if ((self = [super init])) _kept = [[NSMutableDictionary alloc] init];
    return self;
}

- (void)dealloc {
    [_kept release];
    [super dealloc];
}

- (BOOL)screenLocked {
    NSDictionary *session = [(NSDictionary *)CGSessionCopyCurrentDictionary() autorelease];
    if (!session) return YES;   // no one is logged in at the screen
    return [session[@"CGSSessionScreenIsLocked"] boolValue] || ![session[(id)kCGSessionOnConsoleKey] boolValue];
}

- (id)preference:(NSString *)key {
    return [(id)CFPreferencesCopyAppValue((CFStringRef)key, (CFStringRef)PortholeVoiceOverDomain) autorelease];
}

- (BOOL)appleScriptAllowed { return [[self preference:PortholeVoiceOverAppleScript] boolValue]; }

// VoiceOver's process, if it runs as this user.
- (pid_t)voiceOverPid {
    NSString *binary = [PortholeVoiceOverApp stringByAppendingPathComponent:@"Contents/MacOS/VoiceOver"];
    int n = proc_listallpids(NULL, 0);
    if (n <= 0) return 0;
    pid_t *pids = calloc((size_t)n * 2, sizeof(pid_t));
    n = proc_listallpids(pids, (int)((size_t)n * 2 * sizeof(pid_t)));
    pid_t found = 0;
    for (int i = 0; i < n && !found; i++) {
        char path[PROC_PIDPATHINFO_MAXSIZE];
        struct proc_bsdinfo info;
        if (proc_pidpath(pids[i], path, sizeof(path)) <= 0 || strcmp(path, binary.fileSystemRepresentation)) continue;
        if (proc_pidinfo(pids[i], PROC_PIDTBSDINFO, 0, &info, sizeof(info)) == sizeof(info) && info.pbi_uid == getuid())
            found = pids[i];
    }
    free(pids);
    return found;
}

- (BOOL)voiceOverRunning { return [self voiceOverPid] != 0; }

// Waits for `done`, at most `seconds`; a walk's own start gives up on a signal.
- (BOOL)waitUntil:(BOOL (^)(void))done seconds:(NSTimeInterval)seconds {
    NSDate *until = [NSDate dateWithTimeIntervalSinceNow:seconds];
    while (!done()) {
        if ([until timeIntervalSinceNow] <= 0 || (PortholeWalkSignal && !PortholeWalkRestoring)) return NO;
        [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.2]];
    }
    return YES;
}

- (BOOL)setVoiceOverRunning:(BOOL)running within:(NSTimeInterval)seconds {
    int timeout = (int)ceil(seconds);
    if (running) {
        if (![self voiceOverRunning] &&
            ![[NSWorkspace sharedWorkspace] launchApplicationAtURL:[NSURL fileURLWithPath:PortholeVoiceOverApp]
                                                           options:NSWorkspaceLaunchWithoutActivation configuration:@{}
                                                             error:NULL])
            return NO;
        // Running, and finished launching. Not yet asked anything: an AppleEvent sent before it has
        // settled times out, and so do those after it, for long after (PortholeWalkVoiceOverSettle).
        return [self waitUntil:^BOOL { return [self voiceOverRunning]; } seconds:seconds] &&
               [self waitUntil:^BOOL {
                   pid_t pid = [self voiceOverPid];
                   return pid && [[NSRunningApplication runningApplicationWithProcessIdentifier:pid] isFinishedLaunching];
               } seconds:seconds];
    }
    if (![self voiceOverRunning]) return YES;
    [self run:[NSString stringWithFormat:@"with timeout of %d seconds\n  tell application \"VoiceOver\" to quit\nend timeout\n", timeout]
        error:NULL];
    if ([self waitUntil:^BOOL { return ![self voiceOverRunning]; } seconds:seconds]) return YES;
    pid_t pid = [self voiceOverPid];
    if (pid) kill(pid, SIGTERM);
    return [self waitUntil:^BOOL { return ![self voiceOverRunning]; } seconds:2];
}

- (id)followsFocus { return [self preference:PortholeVoiceOverFollowsFocus]; }

- (BOOL)setFollowsFocus:(id)value {
    CFPreferencesSetAppValue((CFStringRef)PortholeVoiceOverFollowsFocus, (CFPropertyListRef)value,
                             (CFStringRef)PortholeVoiceOverDomain);
    return CFPreferencesAppSynchronize((CFStringRef)PortholeVoiceOverDomain) &&
           ((!value && ![self followsFocus]) || [[self followsFocus] isEqual:value]);
}

- (NSNumber *)frontmost {
    NSRunningApplication *front = [[NSWorkspace sharedWorkspace] frontmostApplication];
    return front ? @(front.processIdentifier) : nil;
}

- (void)activate:(NSNumber *)pid {
    [[NSRunningApplication runningApplicationWithProcessIdentifier:pid.intValue]
        activateWithOptions:NSApplicationActivateIgnoringOtherApps];
}

static NSAppleEventDescriptor *PortholeWalkAnswer(NSAppleEventDescriptor *result, NSDictionary *failure, NSInteger *error) {
    if (error) *error = failure ? [failure[NSAppleScriptErrorNumber] integerValue] : 0;
    return failure ? nil : result;
}

- (NSAppleEventDescriptor *)run:(NSString *)source error:(NSInteger *)error {
    NSAppleScript *script = [[[NSAppleScript alloc] initWithSource:source] autorelease];
    NSDictionary *failure = nil;
    NSAppleEventDescriptor *result = [script executeAndReturnError:&failure];
    return PortholeWalkAnswer(result, failure, error);
}

- (NSAppleEventDescriptor *)call:(NSString *)handler of:(NSString *)source with:(NSArray *)arguments error:(NSInteger *)error {
    NSDictionary *failure = nil;
    NSAppleScript *script = _kept[source];
    if (!script) {
        script = [[[NSAppleScript alloc] initWithSource:source] autorelease];
        if (![script compileAndReturnError:&failure]) return PortholeWalkAnswer(nil, failure, error);
        _kept[source] = script;
    }
    // A subroutine event to this process, as the script's handler is called.
    ProcessSerialNumber me = {0, kCurrentProcess};
    NSAppleEventDescriptor *target = [NSAppleEventDescriptor descriptorWithDescriptorType:typeProcessSerialNumber
                                                                                    bytes:&me length:sizeof(me)];
    NSAppleEventDescriptor *event = [NSAppleEventDescriptor appleEventWithEventClass:kASAppleScriptSuite eventID:kASSubroutineEvent
                                                                    targetDescriptor:target returnID:kAutoGenerateReturnID
                                                                       transactionID:kAnyTransactionID];
    [event setParamDescriptor:[NSAppleEventDescriptor descriptorWithString:handler] forKeyword:keyASSubroutineName];
    NSAppleEventDescriptor *list = [NSAppleEventDescriptor listDescriptor];
    for (id a in arguments)
        [list insertDescriptor:[a isKindOfClass:[NSNumber class]] ? [NSAppleEventDescriptor descriptorWithInt32:[a intValue]]
                                                                   : [NSAppleEventDescriptor descriptorWithString:[a description]]
                       atIndex:[list numberOfItems] + 1];
    [event setParamDescriptor:list forKeyword:keyDirectObject];
    NSAppleEventDescriptor *result = [script executeAppleEvent:event error:&failure];
    return PortholeWalkAnswer(result, failure, error);
}

- (void)forget:(NSString *)source { [_kept removeObjectForKey:source]; }

- (double)cpuMillisecondsOf:(pid_t)pid {
    struct proc_taskinfo info;
    if (proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &info, sizeof(info)) != sizeof(info)) return 0;
    mach_timebase_info_data_t base;
    mach_timebase_info(&base);
    return (double)(info.pti_total_user + info.pti_total_system) * base.numer / base.denom / 1e6;
}
@end

id<PortholeVoiceOverDriving> PortholeWalkerSystem(void) { return [[[PortholeWalkerSystemImpl alloc] init] autorelease]; }

NSString *PortholeWalkRefusal(id<PortholeVoiceOverDriving> system) {
    if ([system screenLocked]) return @"The screen is locked; unlock it and run this again.";
    if (![system appleScriptAllowed])
        return @"VoiceOver may not be controlled with AppleScript; allow it in "
                "VoiceOver Utility › General › Allow VoiceOver to be controlled with AppleScript.";
    return nil;
}

#pragma mark Where the cursor is

static BOOL PortholeWalkBelow(NSString *path, NSString *above) {
    if ([above hasSuffix:@":"]) return [path hasPrefix:above] && ![path isEqualToString:above];
    return [path hasPrefix:[above stringByAppendingString:@"/"]];
}

static NSUInteger PortholeWalkDepth(NSString *path) {
    NSString *within = [path substringFromIndex:[path rangeOfString:@":"].location + 1];
    return within.length ? [[within componentsSeparatedByString:@"/"] count] : 0;
}

static BOOL PortholeWalkFrame(NSDictionary *place, NSRect *rect) {
    NSArray *f = place[@"frame"];
    if (![f isKindOfClass:[NSArray class]] || f.count != 4) return NO;
    *rect = NSMakeRect([f[0] doubleValue], [f[1] doubleValue], [f[2] doubleValue], [f[3] doubleValue]);
    return YES;
}

static BOOL PortholeWalkFrameMatches(NSRect r, NSRect bounds) {
    return fabs(NSMinX(r) - NSMinX(bounds)) <= 1 && fabs(NSMinY(r) - NSMinY(bounds)) <= 1 &&
           fabs(NSMaxX(r) - NSMaxX(bounds)) <= 1 && fabs(NSMaxY(r) - NSMaxY(bounds)) <= 1;
}

NSDictionary *PortholeWalkPlaceAt(NSArray *placed, NSRect bounds, NSDictionary *within) {
    NSDictionary *exact = nil, *around = nil;
    NSUInteger exactDepth = NSUIntegerMax;
    CGFloat aroundArea = INFINITY;
    NSPoint centre = NSMakePoint(NSMidX(bounds), NSMidY(bounds));
    for (NSDictionary *p in placed) {
        NSRect r;
        if ((within && !PortholeWalkBelow(p[@"path"], within[@"path"])) || !PortholeWalkFrame(p, &r)) continue;
        NSUInteger depth = PortholeWalkDepth(p[@"path"]);
        if (PortholeWalkFrameMatches(r, bounds) && depth < exactDepth) {
            exact = p;
            exactDepth = depth;
        }
        if (NSPointInRect(centre, r) && r.size.width * r.size.height < aroundArea) {
            around = p;
            aroundArea = r.size.width * r.size.height;
        }
    }
    return exact ?: around;
}

// Every node of window `w`'s snapshot with a ref and a frame.
static void PortholeWalkPlace(NSDictionary *node, NSUInteger w, NSMutableArray *into) {
    if (![node isKindOfClass:[NSDictionary class]]) return;
    id ref = node[@"ref"], frame = node[@"frame"], path = node[@"path"], role = node[@"role"], subrole = node[@"subrole"];
    NSArray *actions = [node[@"actions"] isKindOfClass:[NSArray class]] ? node[@"actions"] : @[];
    NSArray *kids = [node[@"children"] isKindOfClass:[NSArray class]] ? node[@"children"] : @[];
    if ([ref isKindOfClass:[NSString class]] && [frame isKindOfClass:[NSArray class]] && [frame count] == 4 &&
        [path isKindOfClass:[NSString class]])
        [into addObject:@{@"ref": ref, @"frame": frame, @"path": [NSString stringWithFormat:@"%lu:%@", (unsigned long)w, path],
                          @"role": [role isKindOfClass:[NSString class]] ? role : @"",
                          @"subrole": [subrole isKindOfClass:[NSString class]] ? subrole : @"",
                          @"pressable": @([actions containsObject:@"AXPress"]),
                          @"kids": @(kids.count)}];
    for (NSDictionary *c in kids) PortholeWalkPlace(c, w, into);
}

static BOOL PortholeWalkIsContainer(NSDictionary *place) {
    if (![place[@"kids"] unsignedIntegerValue]) return NO;
    for (size_t i = 0; i < sizeof(PortholeWalkContainers) / sizeof(PortholeWalkContainers[0]); i++)
        if ([place[@"role"] isEqual:PortholeWalkContainers[i]]) return YES;
    return NO;
}

// {length, changed, {x1, y1, x2, y2}, took} from a look, else NO. Bounds VoiceOver has none for
// (missing value: live, its cursor on part of Signal's open conversation) are NSZeroRect: it still answered.
static BOOL PortholeWalkLooked(NSAppleEventDescriptor *d, NSInteger *length, BOOL *changed, NSRect *bounds, BOOL *took) {
    if (!d || [d numberOfItems] != 4) return NO;
    NSAppleEventDescriptor *b = [d descriptorAtIndex:3];
    *length = [[[d descriptorAtIndex:1] stringValue] integerValue];
    *changed = [[d descriptorAtIndex:2] booleanValue];
    *took = [[d descriptorAtIndex:4] booleanValue];
    *bounds = NSZeroRect;
    if ([b numberOfItems] != 4) return YES;
    double e[4];
    for (NSInteger i = 0; i < 4; i++) e[i] = [[[b descriptorAtIndex:i + 1] stringValue] doubleValue];
    *bounds = NSMakeRect(e[0], e[1], e[2] - e[0], e[3] - e[1]);
    return YES;
}

#pragma mark The question log, a step at a time

// An entry as the walk passes it on: only the log's own keys, each a word from the vocabulary, a
// ref, a count or a bool (the viewer's log holds nothing else; this makes sure of it).
static NSDictionary *PortholeWalkQuestion(NSDictionary *e) {
    id (^count)(id) = ^id(id v) { return [v isKindOfClass:[NSNumber class]] ? @([v longLongValue]) : (id)[NSNull null]; };
    id param = e[@"param"];
    NSString *q = PortholeAccessibilityKnows(@"ax_actions", e[@"q"]) ? e[@"q"] : PortholeAccessibilityWord(e[@"q"], @"ax_attributes");
    return @{@"t": count(e[@"t"]), @"ref": PortholeAccessibilityServiceRef(e[@"ref"]) ?: (id)[NSNull null], @"q": q,
             @"param": [param isKindOfClass:[NSString class]] ? PortholeAccessibilityWord(param, @"log_words") : (id)[NSNull null],
             @"answer": PortholeAccessibilityWord(e[@"answer"], @"log_words"), @"length": count(e[@"length"]),
             @"empty": @([e[@"empty"] isEqual:@YES])};
}

#pragma mark The walk

// VoiceOver started for the walk and answering: launched (and finished launching), left to settle
// when it wasn't running before, then probed with a short timeout until it answers, all within
// PortholeWalkVoiceOverStart; a signal gives up.
static BOOL PortholeWalkStartVoiceOver(id<PortholeVoiceOverDriving> system, id<PortholeReaderAsking> asker) {
    NSTimeInterval until = [asker now] + PortholeWalkVoiceOverStart;
    BOOL launching = ![system voiceOverRunning];
    if (![system setVoiceOverRunning:YES within:PortholeWalkVoiceOverStart] || PortholeWalkSignal) return NO;
    if (launching) {
        NSTimeInterval settled = [asker now] + PortholeWalkVoiceOverSettle;
        while (!PortholeWalkSignal && [asker now] < settled) [asker pause:MIN(0.25, settled - [asker now])];
    }
    while (!PortholeWalkSignal) {
        if ([system run:PortholeWalkProbeScript error:NULL]) return YES;
        if ([asker now] >= until) return NO;
        [asker pause:PortholeWalkProbeEvery];
    }
    return NO;
}

static void PortholeWalkStop(int signo) { PortholeWalkSignal = signo; }
static const int PortholeWalkSignals[] = {SIGINT, SIGTERM, SIGHUP};
enum { PortholeWalkSignalCount = sizeof(PortholeWalkSignals) / sizeof(PortholeWalkSignals[0]) };

static void PortholeWalkSetMode(NSArray *groups, id<PortholeReaderAsking> asker, NSString *mode) {
    for (id group in groups) [asker setValue:mode attribute:@"PortholeCheckMode" of:group];
}

static void PortholeWalkRefreshMode(NSArray *groups, id<PortholeReaderAsking> asker, NSString *mode,
                                    NSTimeInterval now, NSTimeInterval *modeSet) {
    if (now - *modeSet < PortholeWalkModeEvery) return;
    PortholeWalkSetMode(groups, asker, mode);
    *modeSet = now;
}

// What a look saw, and whether the step ran past a timeout.
typedef struct {
    NSInteger length;
    BOOL changed, slow, took;
    NSRect bounds;
} PortholeWalkSight;

// A move, press, keystroke or Tab: whether VoiceOver (or System Events) took it. One that ran past its
// timeout was delivered all the same, only answered late: it is not sent again, which would move or
// type twice, and the step is slow; the look after it waits for it.
static BOOL PortholeWalkSend(id<PortholeVoiceOverDriving> system, NSString *script, PortholeWalkSight *sight) {
    NSInteger error = 0;
    if ([system run:script error:&error]) return YES;
    if (error != PortholeWalkTimedOut || PortholeWalkSignal || ![system voiceOverRunning]) return NO;
    sight->slow = YES;
    return YES;
}

// A look at what VoiceOver last said and where its cursor is, waiting up to `settle` ms for late
// speech. One that ran past its timeout is asked again, after a pause, given longer (VoiceOver busy
// with a step that asked the app a great deal); not when VoiceOver's process has gone, or for any
// other failure. A look after one whose marker went untaken is slow: what it saw may be older.
static BOOL PortholeWalkLook(id<PortholeVoiceOverDriving> system, id<PortholeReaderAsking> asker, PortholeWalkSight *sight,
                             NSInteger settle) {
    NSInteger error = 0;
    NSAppleEventDescriptor *d = [system call:@"look" of:PortholeWalkLookScript with:@[@(PortholeWalkAnswerWithin), @(settle)]
                                       error:&error];
    if (!d && error == PortholeWalkTimedOut && !PortholeWalkSignal && [system voiceOverRunning]) {
        sight->slow = YES;
        [asker pause:PortholeWalkSlowPause];
        if (PortholeWalkSignal) return NO;
        d = [system call:@"look" of:PortholeWalkLookScript with:@[@(PortholeWalkSlowAnswerWithin), @(settle)] error:&error];
    }
    if (PortholeWalkSignal || !PortholeWalkLooked(d, &sight->length, &sight->changed, &sight->bounds, &sight->took)) return NO;
    if (PortholeWalkMarkerUntaken) sight->slow = YES;
    PortholeWalkMarkerUntaken = !sight->took;
    return YES;
}

// What VoiceOver says between steps (the walk coming to the app, out of an item, to a field focused, to
// the app brought back to the front, to a menu closed) is caught up with: looked at, and so not taken
// for the next step's new phrase. NO as PortholeWalkLook.
static BOOL PortholeWalkCatchUp(id<PortholeVoiceOverDriving> system, id<PortholeReaderAsking> asker) {
    [asker pause:PortholeWalkSpeak];
    PortholeWalkSight between = {0};
    return !PortholeWalkSignal && PortholeWalkLook(system, asker, &between, PortholeWalkSettleSpeech);
}

// Whether the app (`pid`) is in front, for System Events' keystrokes, which go to whatever is: if not,
// it is brought there once, given a moment, and asked again. NO (PortholeWalkLostFront): it can't be,
// and nothing may be typed.
static BOOL PortholeWalkHasFront(id<PortholeVoiceOverDriving> system, id<PortholeReaderAsking> asker, pid_t pid) {
    if ([[system frontmost] isEqual:@(pid)]) return YES;
    [system activate:@(pid)];
    [asker pause:0.5];
    if (!PortholeWalkSignal && [[system frontmost] isEqual:@(pid)]) return YES;
    if (!PortholeWalkSignal) PortholeWalkLostFront = YES;
    return NO;
}

static void PortholeWalkRecordStep(NSMutableArray *steps, NSMutableArray *windows, NSTimeInterval from,
                                   id<PortholeVoiceOverDriving> system, pid_t pid, double cpu,
                                   PortholeWalkSight sight, id ref, NSString *kind) {
    NSInteger length = sight.changed ? sight.length : 0;   // nothing new said: no phrase of its own
    NSMutableDictionary *step = [NSMutableDictionary dictionaryWithDictionary:@{
        @"n": @(steps.count + 1), @"phrase_length": @(length), @"empty": @((BOOL)(length == 0)),
        @"new_phrase": @(sight.changed), @"slow": @(sight.slow),
        @"ref": ref ?: (id)[NSNull null],
        @"cpu_ms": @((long long)llround(MAX(0, [system cpuMillisecondsOf:pid] - cpu)))}];
    if (kind) step[@"kind"] = kind;
    [steps addObject:step];
    [windows addObject:[NSMutableArray arrayWithObject:@(from)]];
}

// Runs `script` (one of System Events' only with the app in front), then looks, waiting up to
// `settle` ms for speech; NO if VoiceOver stopped answering, the app couldn't be brought to the front
// (PortholeWalkLostFront), or the walk was told to stop.
static BOOL PortholeWalkRunAndLook(id<PortholeVoiceOverDriving> system, id<PortholeReaderAsking> asker, pid_t pid,
                                   NSString *script, NSInteger settle, PortholeWalkSight *sight) {
    if ([script rangeOfString:@"\"System Events\""].location != NSNotFound && !PortholeWalkHasFront(system, asker, pid))
        return NO;
    if (!PortholeWalkSend(system, script, sight) || PortholeWalkSignal) return NO;
    [asker pause:PortholeWalkSpeak];
    return !PortholeWalkSignal && PortholeWalkLook(system, asker, sight, settle);
}

// All enabled text fields and text areas under `groups` (each {"element", "ref", "role"}).
static NSArray *PortholeWalkCollectTextFields(NSArray *groups, id<PortholeReaderAsking> asker, NSTimeInterval until) {
    NSMutableArray *found = [NSMutableArray array];
    NSHashTable *seen = [NSHashTable hashTableWithOptions:NSPointerFunctionsObjectPointerPersonality];
    NSMutableArray *stack = [NSMutableArray arrayWithArray:groups];
    for (id g in groups) [seen addObject:g];
    while (stack.count && !PortholeWalkSignal && [asker now] < until) {
        id el = [[stack.lastObject retain] autorelease];
        [stack removeLastObject];
        id role = [asker valueOf:el attribute:NSAccessibilityRoleAttribute];
        id enabled = [asker valueOf:el attribute:NSAccessibilityEnabledAttribute];
        if (([role isEqual:NSAccessibilityTextFieldRole] || [role isEqual:NSAccessibilityTextAreaRole]) &&
            ![enabled isEqual:@NO]) {
            id ref = PortholeAccessibilityServiceRef([asker valueOf:el attribute:@"PortholeRef"]);
            [found addObject:@{@"element": el, @"ref": ref ?: (id)[NSNull null], @"role": role}];
        }
        id children = [asker valueOf:el attribute:NSAccessibilityChildrenAttribute];
        NSArray *kids = [children isKindOfClass:[NSArray class]] ? children : @[];
        for (id kid in [kids reverseObjectEnumerator]) {
            if ([seen containsObject:kid]) continue;
            [seen addObject:kid];
            [stack addObject:kid];
        }
    }
    return found;
}

// Each act phase answers NO once VoiceOver has stopped answering (or the walk was told to stop), so
// that no later phase waits out its timeouts on it.
static BOOL PortholeWalkActTextFields(NSArray *groups, id<PortholeReaderAsking> asker, id<PortholeVoiceOverDriving> system,
                                      pid_t pid, NSString *mode, NSTimeInterval until, NSTimeInterval *modeSet,
                                      NSMutableArray *steps, NSMutableArray *windows) {
    // A line break only in a text area: in a field of one line Return acts (a search box opens its
    // first result), focus leaves, and what is typed after it lands elsewhere.
    NSArray *areaScripts = @[PortholeWalkKeystrokeScript(@"a"), PortholeWalkKeystrokeScript(@"b"),
                             PortholeWalkShiftReturnScript, PortholeWalkKeystrokeScript(@"c"),
                             PortholeWalkLeftScript, PortholeWalkLeftScript, PortholeWalkLeftScript,
                             PortholeWalkRightScript, PortholeWalkRightScript, PortholeWalkRightScript];
    NSArray *fieldScripts = [areaScripts filteredArrayUsingPredicate:
        [NSPredicate predicateWithFormat:@"SELF != %@", PortholeWalkShiftReturnScript]];
    NSArray *fields = PortholeWalkCollectTextFields(groups, asker, until);
    if (fields.count) [system activate:@(pid)];   // a press may have brought another app to the front
    for (NSDictionary *field in fields) {
        if (PortholeWalkSignal || [asker now] >= until) break;
        [asker setValue:@YES attribute:NSAccessibilityFocusedAttribute of:field[@"element"]];
        if (!PortholeWalkCatchUp(system, asker)) return NO;
        NSArray *keyScripts = [field[@"role"] isEqual:NSAccessibilityTextAreaRole] ? areaScripts : fieldScripts;
        for (NSString *script in keyScripts) {
            if (PortholeWalkSignal || [asker now] >= until) break;
            NSTimeInterval from = [asker now];
            if (windows.count && [[windows lastObject] count] == 1) [[windows lastObject] addObject:@(from)];
            PortholeWalkRefreshMode(groups, asker, mode, from, modeSet);
            double cpu = [system cpuMillisecondsOf:pid];
            PortholeWalkSight sight = {0};
            if (!PortholeWalkRunAndLook(system, asker, pid, script, PortholeWalkSettleKeystroke, &sight)) return NO;
            PortholeWalkRecordStep(steps, windows, from, system, pid, cpu, sight, field[@"ref"], @"keystroke");
        }
    }
    return YES;
}

static BOOL PortholeWalkActTabs(id app, NSArray *groups, NSArray *placed, id<PortholeReaderAsking> asker,
                                id<PortholeVoiceOverDriving> system, pid_t pid, NSString *mode,
                                NSTimeInterval until, NSTimeInterval *modeSet,
                                NSMutableArray *steps, NSMutableArray *windows) {
    [system activate:@(pid)];   // Tab goes to whatever is in front
    if (!PortholeWalkCatchUp(system, asker)) return NO;
    for (NSUInteger i = 0; i < 5 && !PortholeWalkSignal && [asker now] < until; i++) {
        NSTimeInterval from = [asker now];
        if (windows.count && [[windows lastObject] count] == 1) [[windows lastObject] addObject:@(from)];
        PortholeWalkRefreshMode(groups, asker, mode, from, modeSet);
        double cpu = [system cpuMillisecondsOf:pid];
        PortholeWalkSight sight = {0};
        if (!PortholeWalkRunAndLook(system, asker, pid, PortholeWalkTabScript, PortholeWalkSettleSpeech, &sight)) return NO;
        id focused = [asker valueOf:app attribute:NSAccessibilityFocusedUIElementAttribute];
        id ref = focused ? PortholeAccessibilityServiceRef([asker valueOf:focused attribute:@"PortholeRef"]) : nil;
        if (!ref) ref = PortholeWalkPlaceAt(placed, sight.bounds, nil)[@"ref"];
        PortholeWalkRecordStep(steps, windows, from, system, pid, cpu, sight, ref, @"tab");
    }
    return YES;
}

static BOOL PortholeWalkActMenus(id app, NSArray *groups, id<PortholeReaderAsking> asker,
                                 id<PortholeVoiceOverDriving> system, pid_t pid, NSString *mode,
                                 NSTimeInterval until, NSTimeInterval *modeSet,
                                 NSMutableArray *steps, NSMutableArray *windows, BOOL *menuOpen) {
    id menuBar = [asker valueOf:app attribute:NSAccessibilityMenuBarAttribute];
    id children = menuBar ? [asker valueOf:menuBar attribute:NSAccessibilityChildrenAttribute] : nil;
    NSArray *items = [children isKindOfClass:[NSArray class]] ? children : @[];
    for (NSUInteger i = 0; i < items.count && !PortholeWalkSignal && [asker now] < until; i++) {
        id item = items[i];
        if ([[asker valueOf:item attribute:NSAccessibilityEnabledAttribute] isEqual:@NO]) continue;
        if (i == 0 && [[asker valueOf:item attribute:NSAccessibilityTitleAttribute] isEqual:@"Apple"]) continue;
        if (![[asker actionNamesOf:item] containsObject:NSAccessibilityPressAction]) continue;
        // Opened only with the app in front: the Escape that closes it goes to whatever is.
        if (!PortholeWalkHasFront(system, asker, pid)) return NO;
        if (!PortholeWalkCatchUp(system, asker)) return NO;
        NSTimeInterval from = [asker now];
        if (windows.count && [[windows lastObject] count] == 1) [[windows lastObject] addObject:@(from)];
        PortholeWalkRefreshMode(groups, asker, mode, from, modeSet);
        double cpu = [system cpuMillisecondsOf:pid];
        *menuOpen = YES;
        if (![asker performAction:NSAccessibilityPressAction of:item]) {   // nothing opened: nothing to close
            *menuOpen = NO;
            continue;
        }
        if (PortholeWalkSignal) return NO;
        [asker pause:PortholeWalkSpeak];
        PortholeWalkSight sight = {0};
        BOOL ok = !PortholeWalkSignal && PortholeWalkLook(system, asker, &sight, PortholeWalkSettleSpeech);
        if (ok) {
            id ref = PortholeAccessibilityServiceRef([asker valueOf:item attribute:@"PortholeRef"]);
            PortholeWalkRecordStep(steps, windows, from, system, pid, cpu, sight, ref, @"menu");
        }
        if (!ok) return NO;   // left open: closed, if the app is still in front, as things are put back
        if (!PortholeWalkHasFront(system, asker, pid)) return NO;
        [system run:PortholeWalkCloseMenuScript error:NULL];
        *menuOpen = NO;
        [asker pause:0.1];
    }
    return YES;
}

NSDictionary *PortholeReaderWalk(id app, pid_t pid, id<PortholeReaderAsking> asker, id<PortholeVoiceOverDriving> system,
                                 NSString *mode, NSUInteger maxSteps, NSString **refusal, int *signalled) {
    if (signalled) *signalled = 0;
    NSString *refused = PortholeWalkRefusal(system);
    if (refusal) *refusal = refused;
    if (refused) return nil;
    NSArray *groups = PortholeReaderGroups(app, asker);
    if (!groups.count) return nil;
    BOOL acting = [mode isEqualToString:@"act"];

    // Where everything is, to tell what VoiceOver's cursor is on; read before the log starts afresh.
    NSMutableArray *placed = [NSMutableArray array];
    for (NSUInteger i = 0; i < groups.count; i++) PortholeWalkPlace(PortholeReaderOutside(groups[i], asker, NULL), i, placed);
    PortholeWalkSetMode(groups, asker, @"off");
    NSTimeInterval since = [asker now];   // the log's t counts from no earlier than this
    PortholeWalkSetMode(groups, asker, mode);
    NSTimeInterval modeSet = [asker now];

    BOOL wasRunning = [system voiceOverRunning];
    id follows = [[system followsFocus] retain];
    NSNumber *front = [[system frontmost] retain];
    struct sigaction stop, before[PortholeWalkSignalCount];
    memset(&stop, 0, sizeof(stop));
    stop.sa_handler = PortholeWalkStop;
    sigemptyset(&stop.sa_mask);
    PortholeWalkSignal = 0;
    PortholeWalkRestoring = NO;
    PortholeWalkMarkerUntaken = NO;
    PortholeWalkLostFront = NO;
    for (int i = 0; i < PortholeWalkSignalCount; i++) sigaction(PortholeWalkSignals[i], &stop, &before[i]);

    NSMutableArray *steps = [NSMutableArray array];
    NSMutableArray *windows = [NSMutableArray array];   // each step's [from, to) in the asker's time
    BOOL restored = NO;
    BOOL menuOpen = NO;
    NSString *ended = nil;   // why it measured less than it might: VoiceOver didn't start, or stopped answering
    @try {
        if (wasRunning) [system setVoiceOverRunning:NO within:PortholeWalkRestoreStep];   // it reads the preference when it starts
        [system setFollowsFocus:@NO];
        BOOL started = !PortholeWalkSignal && PortholeWalkStartVoiceOver(system, asker);
        if (!started && !PortholeWalkSignal) ended = @"voiceover-didnt-start";
        if (started) {
            [system activate:@(pid)];
            [asker pause:PortholeWalkSettle];
            // What VoiceOver said coming to the app is caught up with, so that the first step's phrase
            // is its own.
            [system forget:PortholeWalkLookScript];
            BOOL looked = PortholeWalkCatchUp(system, asker);
            NSTimeInterval until = [asker now] + PortholeWalkLimit;
            NSRect last = NSZeroRect;
            NSDictionary *at = nil;                  // the element the cursor is on
            NSMutableArray *inside = [NSMutableArray array];   // {place, bounds} interacted with, outermost first
            NSMutableSet *pressedKinds = [NSMutableSet set];
            NSString *next = PortholeWalkMoveScript;
            NSUInteger moveSteps = 0;
            BOOL voiceOverStopped = !looked;   // a move, look or press it didn't answer: nothing after it will be
            // Typed first, while the app is as it was left: a press may take it elsewhere (live, one
            // closed Signal's open conversation, and its composer with it).
            if (acting && !voiceOverStopped && !PortholeWalkSignal &&
                !PortholeWalkActTextFields(groups, asker, system, pid, mode, until, &modeSet, steps, windows))
                voiceOverStopped = YES;
            for (NSUInteger tries = 0; tries < 4 * maxSteps + 8 && moveSteps < maxSteps && !voiceOverStopped; tries++) {
                if (PortholeWalkSignal || [asker now] >= until) break;
                NSTimeInterval from = [asker now];
                if (windows.count && [[windows lastObject] count] == 1) [[windows lastObject] addObject:@(from)];
                PortholeWalkRefreshMode(groups, asker, mode, from, &modeSet);
                NSString *script = next;
                next = PortholeWalkMoveScript;
                double cpu = [system cpuMillisecondsOf:pid];
                PortholeWalkSight sight = {0};
                if (!PortholeWalkSend(system, script, &sight)) { voiceOverStopped = YES; break; }
                if (PortholeWalkSignal) break;
                if (script == PortholeWalkOutScript) {   // back on the item interacted with, already a step
                    if (!inside.count) break;
                    NSDictionary *outer = [inside lastObject];
                    id placedAt = outer[@"place"];
                    at = (placedAt == [NSNull null]) ? nil : placedAt;
                    last = [outer[@"bounds"] rectValue];
                    [inside removeLastObject];
                    if (!PortholeWalkCatchUp(system, asker)) {
                        voiceOverStopped = !PortholeWalkSignal;
                        break;
                    }
                    continue;
                }
                [asker pause:PortholeWalkSpeak];
                if (!PortholeWalkLook(system, asker, &sight, PortholeWalkSettleSpeech)) {
                    voiceOverStopped = !PortholeWalkSignal;
                    break;
                }
                NSRect bounds = sight.bounds;
                NSDictionary *within = [inside lastObject][@"place"];
                if ((id)within == [NSNull null]) within = nil;
                NSDictionary *place = PortholeWalkPlaceAt(placed, bounds, script == PortholeWalkIntoScript ? at : within);
                if (script == PortholeWalkIntoScript) {
                    NSRect r = NSZeroRect;
                    BOOL exactChild = place && place != at && ![place[@"ref"] isEqual:at[@"ref"]] &&
                                      PortholeWalkFrame(place, &r) && PortholeWalkFrameMatches(r, bounds);
                    // Refused to enter: bounds stayed on `at` and no child below `at` has those exact bounds.
                    if (NSEqualRects(bounds, last) && !exactChild) continue;
                    [inside addObject:@{@"place": at ?: (id)[NSNull null], @"bounds": [NSValue valueWithRect:last]}];
                } else if (moveSteps && NSEqualRects(bounds, last) && (place == at || [place[@"ref"] isEqual:at[@"ref"]]) &&
                           (!NSIsEmptyRect(bounds) || !sight.changed)) {
                    // It went nowhere: the end of a row, so out of it; the top row's end is the walk's. On
                    // a cursor with no bounds, told by VoiceOver saying nothing new.
                    if (!inside.count) break;
                    next = PortholeWalkOutScript;
                    continue;
                }
                at = place;
                last = bounds;
                moveSteps++;
                PortholeWalkRecordStep(steps, windows, from, system, pid, cpu, sight, place[@"ref"],
                                       acting ? @"move" : nil);
                if (acting && place && [place[@"pressable"] boolValue]) {
                    NSString *kind = [NSString stringWithFormat:@"%@\t%@", place[@"role"] ?: @"", place[@"subrole"] ?: @""];
                    if (![pressedKinds containsObject:kind] && !PortholeWalkSignal && [asker now] < until) {
                        [pressedKinds addObject:kind];
                        NSTimeInterval pfrom = [asker now];
                        if (windows.count && [[windows lastObject] count] == 1) [[windows lastObject] addObject:@(pfrom)];
                        double pcpu = [system cpuMillisecondsOf:pid];
                        PortholeWalkSight psight = {0};
                        if (!PortholeWalkRunAndLook(system, asker, pid, PortholeWalkPerformScript, PortholeWalkSettleSpeech, &psight)) {
                            voiceOverStopped = YES;
                            break;
                        }
                        PortholeWalkRecordStep(steps, windows, pfrom, system, pid, pcpu, psight, place[@"ref"], @"press");
                    }
                }
                if (place && PortholeWalkIsContainer(place)) next = PortholeWalkIntoScript;
            }
            if (acting && !voiceOverStopped && !PortholeWalkSignal && [asker now] < until &&
                !(PortholeWalkActTabs(app, groups, placed, asker, system, pid, mode, until, &modeSet, steps, windows) &&
                  PortholeWalkActMenus(app, groups, asker, system, pid, mode, until, &modeSet, steps, windows, &menuOpen)))
                voiceOverStopped = YES;   // a phase VoiceOver stopped answering in (or a signal, told apart below)
            if (PortholeWalkLostFront && !PortholeWalkSignal) ended = @"lost-the-front";
            else if (voiceOverStopped && !PortholeWalkSignal) ended = @"voiceover-stopped-answering";
            if (windows.count && [[windows lastObject] count] == 1) [[windows lastObject] addObject:@([asker now])];
        }
    } @finally {
        // The preference first, so that whatever cuts this short leaves keyboard focus as it was; again
        // once VoiceOver has quit, which may save its own over it.
        PortholeWalkRestoring = YES;
        // A menu left open is closed briefly (it counts toward PortholeWalkStopWithin), and only with the
        // app in front: the Escape goes to whatever is.
        if (menuOpen && [[system frontmost] isEqual:@(pid)]) [system run:PortholeWalkCloseMenuNowScript error:NULL];
        BOOL ok = [system setFollowsFocus:follows];
        if ([system voiceOverRunning]) ok = [system setVoiceOverRunning:NO within:PortholeWalkRestoreStep] && ok;
        ok = [system setFollowsFocus:follows] && ok;
        if (wasRunning) ok = [system setVoiceOverRunning:YES within:PortholeWalkRestoreStep] && ok;
        if (front) [system activate:front];
        [system forget:PortholeWalkLookScript];   // the last phrase isn't kept past the walk
        id now = [system followsFocus];
        restored = ok && [system voiceOverRunning] == wasRunning && (now == follows || [now isEqual:follows]);
        [follows release];
        [front release];
        PortholeWalkRestoring = NO;
        for (int i = 0; i < PortholeWalkSignalCount; i++) sigaction(PortholeWalkSignals[i], &before[i], NULL);
        if (signalled) *signalled = PortholeWalkSignal;
    }
    if (PortholeWalkSignal) return @{@"steps": steps, @"restored": @(restored)};   // told to stop: no more asking

    // Each step's questions: the log's entries from its move until the next.
    NSArray *log = PortholeReaderLog(app, asker)[@"log"];
    for (NSUInteger i = 0; i < steps.count; i++) {
        NSTimeInterval from = [windows[i][0] doubleValue] - since, to = [windows[i][1] doubleValue] - since;
        NSMutableArray *questions = [NSMutableArray array];
        for (NSDictionary *e in log) {
            if (![e isKindOfClass:[NSDictionary class]] || ![e[@"t"] isKindOfClass:[NSNumber class]]) continue;
            NSTimeInterval t = [e[@"t"] doubleValue] / 1000;
            if (t >= from && t < to) [questions addObject:PortholeWalkQuestion(e)];
        }
        steps[i][@"questions"] = questions;
    }
    if (ended) return @{@"steps": steps, @"restored": @(restored), @"ended": ended};
    return @{@"steps": steps, @"restored": @(restored)};
}
