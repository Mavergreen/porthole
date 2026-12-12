// porthole-a11y-reader: reads a running Porthole viewer's accessibility from outside, through the
// public AX API, as VoiceOver does, for `porthole check-a11y`. Ships in Porthole.app/Contents/MacOS.
//
//   porthole-a11y-reader dump --pid PID   {"windows": [{"title_present", "outside", "inside", "linux", "partial"}]}
//   porthole-a11y-reader mode --pid PID off|observe|act
//   porthole-a11y-reader settle --pid PID {"windows", "elements", "linux": "pending"|"ready"}: how far
//                                         the window has drawn (PortholeReaderSettle), asked once
//   porthole-a11y-reader log --pid PID    {"log": [...], "stats": {...}}
//   porthole-a11y-reader record --pid PID {"windows": [{"records", "window": {"size"}}]}
//   porthole-a11y-reader walk --pid PID --check   nothing, or exits 4 saying why it won't walk
//   porthole-a11y-reader walk --pid PID --mode observe|act [--max-steps N]
//                                         {"steps": [{"n", "phrase_length", "empty", "ref", "questions",
//                                         "cpu_ms"}], "restored", "ended"?}: real VoiceOver moved
//                                         through the window (PortholeAccessibilityWalk.h), then put back
//
// JSON on stdout, never a name, text or value (PortholeAccessibilitySnapshot.h), but for `record`:
// the service's records as the viewer holds them, names and text and all, which `porthole check-a11y
// --record` scrambles in the app's container before writing anything; one line on stderr
// saying why when it fails. Exits 2 when PID has no Porthole window, 3 when this terminal may not
// use accessibility (after asking the system to prompt for it), 4 when `walk` won't take the screen
// (it is locked, or VoiceOver may not be controlled with AppleScript), 64 on a bad command line. A
// walk ended by a signal puts VoiceOver back, then ends by that signal.
#import <Cocoa/Cocoa.h>
#import <ApplicationServices/ApplicationServices.h>
#import "PortholeAccessibilityReader.h"
#import "PortholeAccessibilityWalk.h"
#include <errno.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>

static int usage(void) {
    fprintf(stderr, "usage: porthole-a11y-reader dump|settle|log|record --pid PID\n"
                    "       porthole-a11y-reader mode --pid PID off|observe|act\n"
                    "       porthole-a11y-reader walk --pid PID --check | --mode observe|act [--max-steps N]\n");
    return 64;
}

// What to allow in System Preferences: the terminal this runs in, as far as it says.
static NSString *terminalName(void) {
    NSString *program = [[[NSProcessInfo processInfo] environment] objectForKey:@"TERM_PROGRAM"];
    if ([program isEqualToString:@"Apple_Terminal"]) return @"Terminal";
    if ([program isEqualToString:@"iTerm.app"]) return @"iTerm";
    return program.length ? [program stringByDeletingPathExtension] : @"your terminal";
}

static void printJSON(id object) {
    NSData *data = [NSJSONSerialization dataWithJSONObject:object options:0 error:NULL];
    fwrite(data.bytes, 1, data.length, stdout);
    fputc('\n', stdout);
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc < 4 || strcmp(argv[2], "--pid") != 0) return usage();
        NSString *command = @(argv[1]), *mode = argc > 4 ? @(argv[4]) : nil;
        char *end = NULL;
        long pid = strtol(argv[3], &end, 10);
        if (!*argv[3] || *end || pid <= 0) return usage();
        BOOL isMode = [command isEqualToString:@"mode"], isWalk = [command isEqualToString:@"walk"];
        long maxSteps = 400;
        NSString *walkMode = @"observe";
        BOOL isCheck = isWalk && argc == 5 && !strcmp(argv[4], "--check");
        if (isCheck) {
        } else if (isWalk) {
            if ((argc != 6 && argc != 8) || strcmp(argv[4], "--mode")) return usage();
            walkMode = @(argv[5]);
            if (![@[@"observe", @"act"] containsObject:walkMode]) return usage();
            if (argc == 8) {
                if (strcmp(argv[6], "--max-steps")) return usage();
                maxSteps = strtol(argv[7], &end, 10);
                if (!*argv[7] || *end || maxSteps <= 0) return usage();
            }
        } else if (isMode ? (argc != 5 || ![@[@"off", @"observe", @"act"] containsObject:mode])
                          : (argc != 4 || ![@[@"dump", @"settle", @"log", @"record"] containsObject:command]))
            return usage();

        if (isCheck) {   // whether the walk would take the screen: before anyone is told it will
            NSString *refusal = PortholeWalkRefusal(PortholeWalkerSystem());
            if (!refusal) return 0;
            fprintf(stderr, "porthole-a11y-reader: %s\n", refusal.UTF8String);
            return 4;
        }
        // Asks the system to show its prompt (once); never waits for an answer.
        if (!AXIsProcessTrustedWithOptions((CFDictionaryRef)@{(id)kAXTrustedCheckOptionPrompt: @YES})) {
            fprintf(stderr, "porthole-a11y-reader: allow %s in System Preferences › Security & Privacy › Accessibility\n",
                    terminalName().UTF8String);
            return 3;
        }
        if (kill((pid_t)pid, 0) != 0 && errno == ESRCH) {
            fprintf(stderr, "porthole-a11y-reader: no process %ld\n", pid);
            return 2;
        }
        id app = PortholeReaderApplication((pid_t)pid);
        id<PortholeReaderAsking> asker = PortholeReaderAX();
        id answer = nil;
        if ([command isEqualToString:@"dump"]) answer = PortholeReaderDump(app, asker);
        else if ([command isEqualToString:@"settle"]) answer = PortholeReaderSettle(app, asker);
        else if ([command isEqualToString:@"log"]) answer = PortholeReaderLog(app, asker);
        else if ([command isEqualToString:@"record"]) answer = PortholeReaderRecord(app, asker);
        else if (isWalk) {
            NSString *refusal = nil;
            int signalled = 0;
            @try {
                answer = PortholeReaderWalk(app, (pid_t)pid, asker, PortholeWalkerSystem(), walkMode,
                                            (NSUInteger)maxSteps, &refusal, &signalled);
            } @catch (NSException *e) {   // VoiceOver is back as it was by now
                fprintf(stderr, "porthole-a11y-reader: the walk stopped: %s\n", e.name.UTF8String);
                return 1;
            }
            if (signalled) {
                signal(signalled, SIG_DFL);
                raise(signalled);
            }
            if (refusal) {
                fprintf(stderr, "porthole-a11y-reader: %s\n", refusal.UTF8String);
                return 4;
            }
            if (answer && ![answer[@"restored"] isEqual:@YES])
                fprintf(stderr, "porthole-a11y-reader: VoiceOver may not be as it was; check whether it is on (Command-F5) "
                                "and VoiceOver Utility › Navigation › Keyboard focus follows VoiceOver cursor\n");
        } else {
            NSUInteger set = PortholeReaderSetMode(app, asker, mode);
            if (set) answer = @{@"mode": mode, @"windows": @(set)};
        }
        if (!answer) {
            fprintf(stderr, "porthole-a11y-reader: process %ld has no Porthole window\n", pid);
            return 2;
        }
        printJSON(answer);
        return 0;
    }
}
