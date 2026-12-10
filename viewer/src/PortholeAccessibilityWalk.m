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
// Moves in a row that went nowhere before the walk takes it that there is nowhere left to go.
static const NSUInteger PortholeWalkStuck = 3;

NSString *const PortholeWalkMoveScript =
    @"with timeout of 20 seconds\n"
     "  tell application \"VoiceOver\" to tell vo cursor to move right\n"
     "end timeout\n";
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

- (BOOL)waitUntil:(BOOL (^)(void))done seconds:(NSTimeInterval)seconds {
    NSDate *until = [NSDate dateWithTimeIntervalSinceNow:seconds];
    while (!done()) {
        if ([until timeIntervalSinceNow] <= 0) return NO;
        [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.2]];
    }
    return YES;
}

- (BOOL)setVoiceOverRunning:(BOOL)running {
    if (running) {
        if (![self voiceOverRunning] &&
            ![[NSWorkspace sharedWorkspace] launchApplicationAtURL:[NSURL fileURLWithPath:PortholeVoiceOverApp]
                                                           options:NSWorkspaceLaunchWithoutActivation configuration:@{}
                                                             error:NULL])
            return NO;
        // Running, and answering its AppleScript.
        return [self waitUntil:^BOOL { return [self voiceOverRunning]; } seconds:15] &&
               [self waitUntil:^BOOL {
                   return [self run:@"with timeout of 20 seconds\n"
                                     "  tell application \"VoiceOver\" to get bounds of vo cursor\n"
                                     "end timeout\n"] != nil;
               } seconds:15];
    }
    if (![self voiceOverRunning]) return YES;
    [self run:@"with timeout of 20 seconds\n  tell application \"VoiceOver\" to quit\nend timeout\n"];
    if ([self waitUntil:^BOOL { return ![self voiceOverRunning]; } seconds:10]) return YES;
    pid_t pid = [self voiceOverPid];
    if (pid) kill(pid, SIGTERM);
    return [self waitUntil:^BOOL { return ![self voiceOverRunning]; } seconds:5];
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

#pragma mark Where the cursor is

NSString *PortholeWalkRefAt(NSArray *placed, NSRect bounds) {
    NSString *exact = nil, *around = nil;
    NSInteger exactDepth = -1;
    CGFloat aroundArea = INFINITY;
    NSPoint centre = NSMakePoint(NSMidX(bounds), NSMidY(bounds));
    for (NSDictionary *p in placed) {
        NSArray *f = p[@"frame"];
        NSRect r = NSMakeRect([f[0] doubleValue], [f[1] doubleValue], [f[2] doubleValue], [f[3] doubleValue]);
        if (fabs(NSMinX(r) - NSMinX(bounds)) <= 1 && fabs(NSMinY(r) - NSMinY(bounds)) <= 1 &&
            fabs(NSMaxX(r) - NSMaxX(bounds)) <= 1 && fabs(NSMaxY(r) - NSMaxY(bounds)) <= 1 &&
            [p[@"depth"] integerValue] > exactDepth) {
            exact = p[@"ref"];
            exactDepth = [p[@"depth"] integerValue];
        }
        if (NSPointInRect(centre, r) && r.size.width * r.size.height < aroundArea) {
            around = p[@"ref"];
            aroundArea = r.size.width * r.size.height;
        }
    }
    return exact ?: around;
}

// Every node of a snapshot with a ref and a frame, with its depth.
static void PortholeWalkPlace(NSDictionary *node, NSInteger depth, NSMutableArray *into) {
    if (![node isKindOfClass:[NSDictionary class]]) return;
    id ref = node[@"ref"], frame = node[@"frame"];
    if ([ref isKindOfClass:[NSString class]] && [frame isKindOfClass:[NSArray class]] && [frame count] == 4)
        [into addObject:@{@"ref": ref, @"frame": frame, @"depth": @(depth)}];
    for (NSDictionary *c in node[@"children"]) PortholeWalkPlace(c, depth + 1, into);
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

static volatile sig_atomic_t PortholeWalkSignal;
static void PortholeWalkStop(int signo) { PortholeWalkSignal = signo; }
static const int PortholeWalkSignals[] = {SIGINT, SIGTERM, SIGHUP};
enum { PortholeWalkSignalCount = sizeof(PortholeWalkSignals) / sizeof(PortholeWalkSignals[0]) };

static void PortholeWalkSetMode(NSArray *groups, id<PortholeReaderAsking> asker, NSString *mode) {
    for (id group in groups) [asker setValue:mode attribute:@"PortholeCheckMode" of:group];
}

NSDictionary *PortholeReaderWalk(id app, pid_t pid, id<PortholeReaderAsking> asker, id<PortholeVoiceOverDriving> system,
                                 NSString *mode, NSUInteger maxSteps, NSString **refusal, int *signalled) {
    if (refusal) *refusal = nil;
    if (signalled) *signalled = 0;
    if ([system screenLocked]) {
        if (refusal) *refusal = @"The screen is locked; unlock it and run this again.";
        return nil;
    }
    if (![system appleScriptAllowed]) {
        if (refusal) *refusal = @"VoiceOver may not be controlled with AppleScript; allow it in "
                                 "VoiceOver Utility › General › Allow VoiceOver to be controlled with AppleScript.";
        return nil;
    }
    NSArray *groups = PortholeReaderGroups(app, asker);
    if (!groups.count) return nil;

    // Where everything is, to tell what VoiceOver's cursor is on; read before the log starts afresh.
    NSMutableArray *placed = [NSMutableArray array];
    for (id group in groups) PortholeWalkPlace(PortholeReaderOutside(group, asker, NULL), 0, placed);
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
    for (int i = 0; i < PortholeWalkSignalCount; i++) sigaction(PortholeWalkSignals[i], &stop, &before[i]);

    NSMutableArray *steps = [NSMutableArray array];
    NSMutableArray *windows = [NSMutableArray array];   // each step's [from, to) in the asker's time
    BOOL restored = NO;
    @try {
        if (wasRunning) [system setVoiceOverRunning:NO];   // VoiceOver reads the preference when it starts
        [system setFollowsFocus:@NO];
        if ([system setVoiceOverRunning:YES]) {
            [system activate:@(pid)];
            [asker pause:PortholeWalkSettle];
            NSTimeInterval until = [asker now] + PortholeWalkLimit;
            NSRect last = NSZeroRect;
            NSUInteger stuck = 0;
            for (NSUInteger moves = 0; moves < maxSteps; moves++) {
                if (PortholeWalkSignal || [asker now] >= until) break;
                NSTimeInterval from = [asker now];
                if (windows.count && [[windows lastObject] count] == 1) [[windows lastObject] addObject:@(from)];
                if (from - modeSet >= PortholeWalkModeEvery) {
                    PortholeWalkSetMode(groups, asker, mode);   // observe again: the log goes on
                    modeSet = from;
                }
                double cpu = [system cpuMillisecondsOf:pid];
                if (![system run:PortholeWalkMoveScript]) break;
                [asker pause:PortholeWalkSpeak];
                NSInteger length = 0;
                NSRect bounds;
                if (!PortholeWalkLooked([system run:PortholeWalkLookScript], &length, &bounds)) break;
                if (steps.count && NSEqualRects(bounds, last)) {   // it went nowhere
                    if (++stuck >= PortholeWalkStuck) break;
                    continue;
                }
                stuck = 0;
                last = bounds;
                [steps addObject:[NSMutableDictionary dictionaryWithDictionary:@{
                    @"n": @(steps.count + 1), @"phrase_length": @(length), @"empty": @(length == 0),
                    @"ref": PortholeWalkRefAt(placed, bounds) ?: (id)[NSNull null],
                    @"cpu_ms": @((long long)llround(MAX(0, [system cpuMillisecondsOf:pid] - cpu)))}]];
                [windows addObject:[NSMutableArray arrayWithObject:@(from)]];
            }
            if (windows.count && [[windows lastObject] count] == 1) [[windows lastObject] addObject:@([asker now])];
        }
    } @finally {
        BOOL ok = YES;
        if ([system voiceOverRunning]) ok = [system setVoiceOverRunning:NO] && ok;
        ok = [system setFollowsFocus:follows] && ok;
        if (wasRunning) ok = [system setVoiceOverRunning:YES] && ok;
        if (front) [system activate:front];
        id now = [system followsFocus];
        restored = ok && [system voiceOverRunning] == wasRunning && (now == follows || [now isEqual:follows]);
        [follows release];
        [front release];
        for (int i = 0; i < PortholeWalkSignalCount; i++) sigaction(PortholeWalkSignals[i], &before[i], NULL);
        if (signalled) *signalled = PortholeWalkSignal;
    }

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
    return @{@"steps": steps, @"restored": @(restored)};
}
