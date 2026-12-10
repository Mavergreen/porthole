// porthole-a11y-reader: reads a running Porthole viewer's accessibility from outside, through the
// public AX API, as VoiceOver does, for `porthole check-a11y`. Ships in Porthole.app/Contents/MacOS.
//
//   porthole-a11y-reader dump --pid PID   {"windows": [{"title_present", "outside", "inside", "linux", "partial"}]}
//   porthole-a11y-reader mode --pid PID off|observe|act
//   porthole-a11y-reader log --pid PID    {"log": [...], "stats": {...}}
//   porthole-a11y-reader record --pid PID {"windows": [{"records", "window": {"size"}}]}
//
// JSON on stdout, never a name, text or value (PortholeAccessibilitySnapshot.h), but for `record`:
// the service's records as the viewer holds them, names and text and all, which `porthole check-a11y
// --record` scrambles in the app's container before writing anything; one line on stderr
// saying why when it fails. Exits 2 when PID has no Porthole window, 3 when this terminal may not
// use accessibility (after asking the system to prompt for it), 64 on a bad command line.
#import <Cocoa/Cocoa.h>
#import <ApplicationServices/ApplicationServices.h>
#import "PortholeAccessibilityReader.h"
#include <errno.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>

static int usage(void) {
    fprintf(stderr, "usage: porthole-a11y-reader dump|log|record --pid PID\n"
                    "       porthole-a11y-reader mode --pid PID off|observe|act\n");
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
        BOOL isMode = [command isEqualToString:@"mode"];
        if (isMode ? (argc != 5 || ![@[@"off", @"observe", @"act"] containsObject:mode])
                   : (argc != 4 || ![@[@"dump", @"log", @"record"] containsObject:command]))
            return usage();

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
        else if ([command isEqualToString:@"log"]) answer = PortholeReaderLog(app, asker);
        else if ([command isEqualToString:@"record"]) answer = PortholeReaderRecord(app, asker);
        else {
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
