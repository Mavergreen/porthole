#import "PortholeAccessibilityWalk.h"
#import "PortholeAccessibilityReduction.h"
#import <ApplicationServices/ApplicationServices.h>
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
static const NSTimeInterval PortholeWalkRestoreStep = 5, PortholeWalkProbeEvery = 0.5;
const NSTimeInterval PortholeWalkVoiceOverSettle = 5, PortholeWalkVoiceOverStart = 30;
// 20 s (the AppleScript under way) + 12 s (quitting: 5 s, 5 s, 2 s) + 10 s (starting: 5 s to run,
// 5 s to finish launching) = 42 s, with a margin. A start the walk makes gives up on a signal.
const NSTimeInterval PortholeWalkStopWithin = 60;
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
NSString *const PortholeWalkProbeScript =
    @"with timeout of 2 seconds\n  tell application \"VoiceOver\" to get bounds of vo cursor\nend timeout\n";

NSString *PortholeWalkKeystrokeScript(NSString *character) {
    return [NSString stringWithFormat:@"with timeout of 20 seconds\n"
                                       "  tell application \"System Events\" to keystroke \"%@\"\n"
                                       "end timeout\n", character ?: @""];
}
// The phrase is measured where it is: only its length comes back.
NSString *const PortholeWalkLookScript =
    @"with timeout of 20 seconds\n"
     "  tell application \"VoiceOver\"\n"
     "    try\n"
     "      set p to content of last phrase\n"
     "    on error\n"
     "      set p to \"\"\n"
     "    end try\n"
     "    set b to bounds of vo cursor\n"
     "  end tell\n"
     "end timeout\n"
     "if p is missing value then set p to \"\"\n"
     "return {length of p, b}\n";

// Set by SIGINT, SIGTERM or SIGHUP while a walk runs; and whether it is putting VoiceOver back (which
// a signal doesn't cut short).
static volatile sig_atomic_t PortholeWalkSignal;
static BOOL PortholeWalkRestoring;

#pragma mark The Mac and VoiceOver, for real

static NSString *const PortholeVoiceOverApp = @"/System/Library/CoreServices/VoiceOver.app";
static NSString *const PortholeVoiceOverDomain = @"com.apple.VoiceOver4/default";
static NSString *const PortholeVoiceOverAppleScript = @"SCREnableAppleScript";
static NSString *const PortholeVoiceOverFollowsFocus = @"SCRConfigurationCursorTrackingVOToKB";

@interface PortholeWalkerSystemImpl : NSObject <PortholeVoiceOverDriving>
@end

@implementation PortholeWalkerSystemImpl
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
    [self run:[NSString stringWithFormat:@"with timeout of %d seconds\n  tell application \"VoiceOver\" to quit\nend timeout\n", timeout]];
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

- (NSAppleEventDescriptor *)run:(NSString *)source {
    NSAppleScript *script = [[[NSAppleScript alloc] initWithSource:source] autorelease];
    NSDictionary *error = nil;
    NSAppleEventDescriptor *result = [script executeAndReturnError:&error];
    return error ? nil : result;
}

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

// {length, {x1, y1, x2, y2}} from a look, else NO.
static BOOL PortholeWalkLooked(NSAppleEventDescriptor *d, NSInteger *length, NSRect *bounds) {
    if (!d || [d numberOfItems] != 2) return NO;
    NSAppleEventDescriptor *b = [d descriptorAtIndex:2];
    if ([b numberOfItems] != 4) return NO;
    double e[4];
    for (NSInteger i = 0; i < 4; i++) e[i] = [[[b descriptorAtIndex:i + 1] stringValue] doubleValue];
    *length = [[[d descriptorAtIndex:1] stringValue] integerValue];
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
        if ([system run:PortholeWalkProbeScript]) return YES;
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

static void PortholeWalkRecordStep(NSMutableArray *steps, NSMutableArray *windows, NSTimeInterval from,
                                   id<PortholeVoiceOverDriving> system, pid_t pid, double cpu,
                                   NSInteger length, id ref, NSString *kind) {
    NSMutableDictionary *step = [NSMutableDictionary dictionaryWithDictionary:@{
        @"n": @(steps.count + 1), @"phrase_length": @(length), @"empty": @((BOOL)(length == 0)),
        @"ref": ref ?: (id)[NSNull null],
        @"cpu_ms": @((long long)llround(MAX(0, [system cpuMillisecondsOf:pid] - cpu)))}];
    if (kind) step[@"kind"] = kind;
    [steps addObject:step];
    [windows addObject:[NSMutableArray arrayWithObject:@(from)]];
}

// Close the previous step's [from, to) window at `from` and run `script` + look, returning NO if VoiceOver stopped.
static BOOL PortholeWalkRunAndLook(id<PortholeVoiceOverDriving> system, id<PortholeReaderAsking> asker,
                                   NSString *script, NSInteger *length, NSRect *bounds) {
    if (![system run:script] || PortholeWalkSignal) return NO;
    [asker pause:PortholeWalkSpeak];
    return !PortholeWalkSignal && PortholeWalkLooked([system run:PortholeWalkLookScript], length, bounds);
}

// All enabled text fields and text areas under `groups` (each {"element", "ref"}).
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
            [found addObject:@{@"element": el, @"ref": ref ?: (id)[NSNull null]}];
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
    NSArray *keyScripts = @[PortholeWalkKeystrokeScript(@"a"), PortholeWalkKeystrokeScript(@"b"),
                            PortholeWalkShiftReturnScript, PortholeWalkKeystrokeScript(@"c"),
                            PortholeWalkLeftScript, PortholeWalkLeftScript, PortholeWalkLeftScript,
                            PortholeWalkRightScript, PortholeWalkRightScript, PortholeWalkRightScript];
    NSArray *fields = PortholeWalkCollectTextFields(groups, asker, until);
    if (fields.count) [system activate:@(pid)];   // a press may have brought another app to the front
    for (NSDictionary *field in fields) {
        if (PortholeWalkSignal || [asker now] >= until) break;
        [asker setValue:@YES attribute:NSAccessibilityFocusedAttribute of:field[@"element"]];
        [asker pause:PortholeWalkSpeak];
        for (NSString *script in keyScripts) {
            if (PortholeWalkSignal || [asker now] >= until) break;
            NSTimeInterval from = [asker now];
            if (windows.count && [[windows lastObject] count] == 1) [[windows lastObject] addObject:@(from)];
            PortholeWalkRefreshMode(groups, asker, mode, from, modeSet);
            double cpu = [system cpuMillisecondsOf:pid];
            NSInteger length = 0;
            NSRect bounds = NSZeroRect;
            if (!PortholeWalkRunAndLook(system, asker, script, &length, &bounds)) return NO;
            PortholeWalkRecordStep(steps, windows, from, system, pid, cpu, length, field[@"ref"], @"keystroke");
        }
    }
    return YES;
}

static BOOL PortholeWalkActTabs(id app, NSArray *groups, NSArray *placed, id<PortholeReaderAsking> asker,
                                id<PortholeVoiceOverDriving> system, pid_t pid, NSString *mode,
                                NSTimeInterval until, NSTimeInterval *modeSet,
                                NSMutableArray *steps, NSMutableArray *windows) {
    [system activate:@(pid)];   // Tab goes to whatever is in front
    for (NSUInteger i = 0; i < 5 && !PortholeWalkSignal && [asker now] < until; i++) {
        NSTimeInterval from = [asker now];
        if (windows.count && [[windows lastObject] count] == 1) [[windows lastObject] addObject:@(from)];
        PortholeWalkRefreshMode(groups, asker, mode, from, modeSet);
        double cpu = [system cpuMillisecondsOf:pid];
        NSInteger length = 0;
        NSRect bounds = NSZeroRect;
        if (!PortholeWalkRunAndLook(system, asker, PortholeWalkTabScript, &length, &bounds)) return NO;
        id focused = [asker valueOf:app attribute:NSAccessibilityFocusedUIElementAttribute];
        id ref = focused ? PortholeAccessibilityServiceRef([asker valueOf:focused attribute:@"PortholeRef"]) : nil;
        if (!ref) ref = PortholeWalkPlaceAt(placed, bounds, nil)[@"ref"];
        PortholeWalkRecordStep(steps, windows, from, system, pid, cpu, length, ref, @"tab");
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
        NSTimeInterval from = [asker now];
        if (windows.count && [[windows lastObject] count] == 1) [[windows lastObject] addObject:@(from)];
        PortholeWalkRefreshMode(groups, asker, mode, from, modeSet);
        double cpu = [system cpuMillisecondsOf:pid];
        *menuOpen = YES;
        [asker performAction:NSAccessibilityPressAction of:item];
        if (PortholeWalkSignal) return NO;
        [asker pause:PortholeWalkSpeak];
        NSInteger length = 0;
        NSRect bounds = NSZeroRect;
        BOOL ok = !PortholeWalkSignal && PortholeWalkLooked([system run:PortholeWalkLookScript], &length, &bounds);
        if (ok) {
            id ref = PortholeAccessibilityServiceRef([asker valueOf:item attribute:@"PortholeRef"]);
            PortholeWalkRecordStep(steps, windows, from, system, pid, cpu, length, ref, @"menu");
        }
        [system run:PortholeWalkCloseMenuScript];
        *menuOpen = NO;
        [asker pause:0.1];
        if (!ok) return NO;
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
            NSTimeInterval until = [asker now] + PortholeWalkLimit;
            NSRect last = NSZeroRect;
            NSDictionary *at = nil;                  // the element the cursor is on
            NSMutableArray *inside = [NSMutableArray array];   // {place, bounds} interacted with, outermost first
            NSMutableSet *pressedKinds = [NSMutableSet set];
            NSString *next = PortholeWalkMoveScript;
            NSUInteger moveSteps = 0;
            BOOL voiceOverStopped = NO;   // a move, look or press it didn't answer: nothing after it will be
            for (NSUInteger tries = 0; tries < 4 * maxSteps + 8 && moveSteps < maxSteps; tries++) {
                if (PortholeWalkSignal || [asker now] >= until) break;
                NSTimeInterval from = [asker now];
                if (windows.count && [[windows lastObject] count] == 1) [[windows lastObject] addObject:@(from)];
                PortholeWalkRefreshMode(groups, asker, mode, from, &modeSet);
                NSString *script = next;
                next = PortholeWalkMoveScript;
                double cpu = [system cpuMillisecondsOf:pid];
                if (![system run:script]) { voiceOverStopped = YES; break; }
                if (PortholeWalkSignal) break;
                if (script == PortholeWalkOutScript) {   // back on the item interacted with, already a step
                    if (!inside.count) break;
                    NSDictionary *outer = [inside lastObject];
                    id placedAt = outer[@"place"];
                    at = (placedAt == [NSNull null]) ? nil : placedAt;
                    last = [outer[@"bounds"] rectValue];
                    [inside removeLastObject];
                    continue;
                }
                [asker pause:PortholeWalkSpeak];
                NSInteger length = 0;
                NSRect bounds;
                if (!PortholeWalkLooked([system run:PortholeWalkLookScript], &length, &bounds)) {
                    voiceOverStopped = YES;
                    break;
                }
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
                } else if (moveSteps && NSEqualRects(bounds, last) && (place == at || [place[@"ref"] isEqual:at[@"ref"]])) {
                    // It went nowhere: the end of a row, so out of it; the top row's end is the walk's.
                    if (!inside.count) break;
                    next = PortholeWalkOutScript;
                    continue;
                }
                at = place;
                last = bounds;
                moveSteps++;
                PortholeWalkRecordStep(steps, windows, from, system, pid, cpu, length, place[@"ref"],
                                       acting ? @"move" : nil);
                if (acting && place && [place[@"pressable"] boolValue]) {
                    NSString *kind = [NSString stringWithFormat:@"%@\t%@", place[@"role"] ?: @"", place[@"subrole"] ?: @""];
                    if (![pressedKinds containsObject:kind] && !PortholeWalkSignal && [asker now] < until) {
                        [pressedKinds addObject:kind];
                        NSTimeInterval pfrom = [asker now];
                        if (windows.count && [[windows lastObject] count] == 1) [[windows lastObject] addObject:@(pfrom)];
                        double pcpu = [system cpuMillisecondsOf:pid];
                        NSInteger plen = 0;
                        NSRect pbounds = NSZeroRect;
                        if (!PortholeWalkRunAndLook(system, asker, PortholeWalkPerformScript, &plen, &pbounds)) {
                            voiceOverStopped = YES;
                            break;
                        }
                        PortholeWalkRecordStep(steps, windows, pfrom, system, pid, pcpu, plen, place[@"ref"], @"press");
                    }
                }
                if (place && PortholeWalkIsContainer(place)) next = PortholeWalkIntoScript;
            }
            if (acting && !voiceOverStopped && !PortholeWalkSignal && [asker now] < until &&
                !(PortholeWalkActTextFields(groups, asker, system, pid, mode, until, &modeSet, steps, windows) &&
                  PortholeWalkActTabs(app, groups, placed, asker, system, pid, mode, until, &modeSet, steps, windows) &&
                  PortholeWalkActMenus(app, groups, asker, system, pid, mode, until, &modeSet, steps, windows, &menuOpen)))
                voiceOverStopped = YES;   // a phase VoiceOver stopped answering in (or a signal, told apart below)
            if (voiceOverStopped && !PortholeWalkSignal) ended = @"voiceover-stopped-answering";
            if (windows.count && [[windows lastObject] count] == 1) [[windows lastObject] addObject:@([asker now])];
        }
    } @finally {
        // The preference first, so that whatever cuts this short leaves keyboard focus as it was; again
        // once VoiceOver has quit, which may save its own over it.
        PortholeWalkRestoring = YES;
        if (menuOpen) [system run:PortholeWalkCloseMenuScript];
        BOOL ok = [system setFollowsFocus:follows];
        if ([system voiceOverRunning]) ok = [system setVoiceOverRunning:NO within:PortholeWalkRestoreStep] && ok;
        ok = [system setFollowsFocus:follows] && ok;
        if (wasRunning) ok = [system setVoiceOverRunning:YES within:PortholeWalkRestoreStep] && ok;
        if (front) [system activate:front];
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
