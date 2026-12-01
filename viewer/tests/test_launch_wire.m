#import <Cocoa/Cocoa.h>
#import "PortholeLaunchSession.h"
#include <unistd.h>
#include <assert.h>
#include <sys/resource.h>
#include <sys/stat.h>

@interface Rec : NSObject <PortholeLaunchSessionDelegate>
@property(retain) NSMutableArray *events;
@property(assign) BOOL ticked;
@end
@implementation Rec
- (id)init { if ((self = [super init])) _events = [[NSMutableArray alloc] init]; return self; }
- (void)dealloc { [_events release]; [super dealloc]; }
- (void)launchSession:(id)s step:(NSString *)t routine:(BOOL)routine {
    [_events addObject:[(routine ? @"routine:" : @"step:") stringByAppendingString:t]]; }
- (void)launchSession:(id)s progress:(double)f { [_events addObject:[NSString stringWithFormat:@"progress:%.2f", f]]; }
- (void)launchSession:(id)s ask:(NSString *)i text:(NSString *)t choices:(NSArray *)c {
    [_events addObject:[NSString stringWithFormat:@"ask:%@:%lu", i, (unsigned long)c.count]]; }
- (void)launchSession:(id)s failed:(NSString *)t detail:(NSString *)d { [_events addObject:[@"failed:" stringByAppendingString:t]]; }
- (void)launchSession:(id)s readyWithSocket:(NSString *)k icon:(NSString *)i image:(NSString *)m {
    [_events addObject:[NSString stringWithFormat:@"ready:%@:%@:%@", k, i, m]]; }
- (void)launchSessionPrepared:(id)s { [_events addObject:@"prepared"]; }
- (void)launchSessionQuiet:(id)s { [_events addObject:@"quiet"]; }
- (void)tick:(NSTimer *)timer { (void)timer; _ticked = YES; }
@end

static void pump(BOOL (^cond)(void)) {
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:2.0];
    while (!cond() && [deadline timeIntervalSinceNow] > 0)
        [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
}
static void put(int fd, const char *s) { write(fd, s, strlen(s)); }

// ---- The hold: read before AppKit runs, deliver nothing until start, then replay in order. ----
typedef struct { int toViewer[2], toLauncher[2]; } Pipes;
static PortholeLaunchSession *holdSession(Pipes *p, Rec **rec) {
    assert(pipe(p->toViewer) == 0 && pipe(p->toLauncher) == 0);
    PortholeLaunchSession *s = [[[PortholeLaunchSession alloc] initWithReadFD:p->toViewer[0] writeFD:p->toLauncher[1]] autorelease];
    *rec = [[[Rec alloc] init] autorelease]; s.delegate = *rec;
    return s;
}
static NSDate *in(double sec) { return [NSDate dateWithTimeIntervalSinceNow:sec]; }

static void hold_ends_on_ready(void) {
    Pipes p; Rec *r; PortholeLaunchSession *s = holdSession(&p, &r);
    put(p.toViewer[1], "{\"t\":\"step\",\"text\":\"a\",\"routine\":true}\n{\"t\":\"progress\",\"fraction\":0.5}\n");
    put(p.toViewer[1], "{\"t\":\"ready\",\"socket\":\"/s\"}\n");
    assert([s holdUntil:in(2)] == PortholeHoldReady);
    assert(r.events.count == 0);
    [s start];
    assert([r.events isEqualToArray:(@[@"routine:a", @"progress:0.50", @"ready:/s::"])]);
}

static void hold_ends_on_ask(void) {
    Pipes p; Rec *r; PortholeLaunchSession *s = holdSession(&p, &r);
    put(p.toViewer[1], "{\"t\":\"step\",\"text\":\"a\",\"routine\":true}\n{\"t\":\"ask\",\"id\":\"q1\",\"text\":\"?\",\"choices\":[\"A\",\"B\"]}\n");
    assert([s holdUntil:in(2)] == PortholeHoldNeedsApp);
    [s start];
    assert([[r.events lastObject] isEqualToString:@"ask:q1:2"]);
}

static void hold_ends_on_quiet(void) {
    Pipes p; Rec *r; PortholeLaunchSession *s = holdSession(&p, &r);
    put(p.toViewer[1], "{\"t\":\"quiet\"}\n");
    assert([s holdUntil:in(2)] == PortholeHoldNeedsApp);
}

static void hold_ends_on_a_work_step(void) {
    Pipes p; Rec *r; PortholeLaunchSession *s = holdSession(&p, &r);
    put(p.toViewer[1], "{\"t\":\"step\",\"text\":\"Downloading\"}\n");
    assert([s holdUntil:in(2)] == PortholeHoldNeedsApp);
}

static void hold_reads_a_line_split_across_writes(void) {
    Pipes p; Rec *r; PortholeLaunchSession *s = holdSession(&p, &r);
    int w = p.toViewer[1];
    put(w, "{\"t\":\"ready\",\"so");
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.1 * NSEC_PER_SEC)),
                   dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{ put(w, "cket\":\"/s\"}\n"); });
    assert([s holdUntil:in(2)] == PortholeHoldReady);
}

static void hold_times_out(void) {
    Pipes p; Rec *r; PortholeLaunchSession *s = holdSession(&p, &r);
    NSDate *t0 = [NSDate date];
    assert([s holdUntil:in(0.3)] == PortholeHoldDeadline);
    double e = -[t0 timeIntervalSinceNow];
    assert(e >= 0.29 && e < 1.0);
}

static void hold_partial_line_completes_after_start(void) {
    Pipes p; Rec *r; PortholeLaunchSession *s = holdSession(&p, &r);
    put(p.toViewer[1], "{\"t\":\"step\",\"text\":\"a\",\"routine\":true}\n{\"t\":\"rea");
    assert([s holdUntil:in(0.3)] == PortholeHoldDeadline);
    [s start];
    put(p.toViewer[1], "dy\",\"socket\":\"/s\"}\n");
    pump(^BOOL{ return r.events.count >= 2; });
    assert([r.events isEqualToArray:(@[@"routine:a", @"ready:/s::"])]);
}

static void hold_sees_eof(void) {
    Pipes p; Rec *r; PortholeLaunchSession *s = holdSession(&p, &r);
    close(p.toViewer[1]);
    assert([s holdUntil:in(2)] == PortholeHoldEnded);
    [s start];
    pump(^BOOL{ return r.events.count >= 2; });   // time for a wrongful second report
    assert(r.events.count == 1 && [r.events[0] isEqualToString:@"failed:The app's setup stopped unexpectedly."]);
}

static void ready_then_eof_reports_no_failure(void) {
    Pipes p; Rec *r; PortholeLaunchSession *s = holdSession(&p, &r);
    put(p.toViewer[1], "{\"t\":\"ready\",\"socket\":\"/s\"}\n");
    close(p.toViewer[1]);
    assert([s holdUntil:in(2)] == PortholeHoldReady);
    [s start];
    pump(^BOOL{ return r.events.count >= 2; });
    assert([r.events isEqualToArray:(@[@"ready:/s::"])]);
}

// A launcher that dies silently during the hold: its termination report may run before the delegate
// exists (AppKit services the main queue before didFinishLaunching). The failure must still arrive.
static void silent_exit_during_hold_still_fails(void) {
    PortholeLaunchSession *s = [[[PortholeLaunchSession alloc] initWithLauncher:@"/usr/bin/false" arguments:@[]] autorelease];
    assert([s holdUntil:in(2)] == PortholeHoldEnded);
    pump(^BOOL{ return NO; });   // the termination handler's main-queue report runs now, with no delegate
    Rec *r = [[[Rec alloc] init] autorelease]; s.delegate = r;
    [s start];
    pump(^BOOL{ return r.events.count >= 2; });
    assert(r.events.count == 1 && [r.events[0] hasPrefix:@"failed:"]);
}

int main(void) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        // Host lock/power sources must run while the pre-AppKit launch is held.
        Pipes hp; Rec *hr; PortholeLaunchSession *hs = holdSession(&hp, &hr);
        [NSTimer scheduledTimerWithTimeInterval:0.02 target:hr selector:@selector(tick:) userInfo:nil repeats:NO];
        assert([hs holdUntil:in(0.1)] == PortholeHoldDeadline);
        assert(hr.ticked && hr.events.count == 0);
        close(hp.toViewer[0]); close(hp.toViewer[1]); close(hp.toLauncher[0]); close(hp.toLauncher[1]);
        // Parser.
        assert([PortholeLaunchSession messageFromLine:@"{\"t\":\"step\",\"text\":\"x\"}"] != nil);
        assert([PortholeLaunchSession messageFromLine:@"Step 4/7 : RUN apt-get"] == nil);
        assert([PortholeLaunchSession messageFromLine:@"{\"no\":\"t\"}"] == nil);
        assert([PortholeLaunchSession messageFromLine:@"[1,2]"] == nil);

        int toViewer[2], toLauncher[2];
        assert(pipe(toViewer) == 0 && pipe(toLauncher) == 0);
        PortholeLaunchSession *s = [[[PortholeLaunchSession alloc] initWithReadFD:toViewer[0] writeFD:toLauncher[1]] autorelease];
        Rec *r = [[[Rec alloc] init] autorelease];
        s.delegate = r; [s start];

        put(toViewer[1], "{\"t\":\"step\",\"text\":\"Downloading\"}\nnot json at all\n{\"t\":\"progress\",\"fraction\":0.5}\n");
        put(toViewer[1], "{\"t\":\"quiet\"}\n");
        pump(^BOOL{ return r.events.count >= 3; });
        assert([r.events[2] isEqualToString:@"quiet"]);
        [r.events removeLastObject];
        put(toViewer[1], "{\"t\":\"ask\",\"id\":\"q1\",\"text\":\"?\",\"choices\":[\"Keep\",\"Delete\"]}\n");
        pump(^BOOL{ return r.events.count >= 3; });
        assert([r.events[0] isEqualToString:@"step:Downloading"]);
        assert([r.events[1] isEqualToString:@"progress:0.50"]);
        assert([r.events[2] isEqualToString:@"ask:q1:2"]);

        [s answer:@"q1" choice:@"Delete"];
        char buf[256]; ssize_t n = read(toLauncher[0], buf, sizeof buf - 1); assert(n > 0); buf[n] = 0;
        assert(strstr(buf, "\"answer\"") && strstr(buf, "\"q1\"") && strstr(buf, "\"Delete\"") && buf[n-1] == '\n');

        put(toViewer[1], "{\"t\":\"ready\",\"socket\":\"/tmp/x.sock\",\"icon\":\"\",\"image\":\"sha256:run\"}\n");
        pump(^BOOL{ return r.events.count >= 4; });
        assert([r.events[3] isEqualToString:@"ready:/tmp/x.sock::sha256:run"]);

        // A second session whose launcher dies without a word -> failed.
        int p2[2], q2[2]; assert(pipe(p2) == 0 && pipe(q2) == 0);
        PortholeLaunchSession *s2 = [[[PortholeLaunchSession alloc] initWithReadFD:p2[0] writeFD:q2[1]] autorelease];
        Rec *r2 = [[[Rec alloc] init] autorelease]; s2.delegate = r2; [s2 start];
        close(p2[1]);
        pump(^BOOL{ return r2.events.count >= 1; });
        assert([r2.events[0] hasPrefix:@"failed:"]);

        // A launcher that exits while a background child still holds its stdout -> failed, not a wait
        // for the child.
        PortholeLaunchSession *s3 = [[[PortholeLaunchSession alloc] initWithLauncher:@"/bin/sh"
            arguments:@[@"-c", @"echo gone >&2; sleep 6 & exit 0"]] autorelease];
        Rec *r3 = [[[Rec alloc] init] autorelease]; s3.delegate = r3; [s3 start];
        pump(^BOOL{ return r3.events.count >= 1; });
        assert(r3.events.count == 1 && [r3.events[0] hasPrefix:@"failed:"]);

        // After the launcher is done, its stderr at EOF costs nothing.
        PortholeLaunchSession *s4 = [[[PortholeLaunchSession alloc] initWithLauncher:@"/bin/sh"
            arguments:@[@"-c", @"echo '{\"t\":\"ready\",\"socket\":\"/tmp/y.sock\"}'"]] autorelease];
        Rec *r4 = [[[Rec alloc] init] autorelease]; s4.delegate = r4; [s4 start];
        pump(^BOOL{ return r4.events.count >= 1; });
        assert([r4.events[0] isEqualToString:@"ready:/tmp/y.sock::"]);   // no image named: empty
        struct rusage a, b; getrusage(RUSAGE_SELF, &a);
        sleep(1);   // the readers run on their own threads; this thread stays idle
        getrusage(RUSAGE_SELF, &b);
        double cpu = (b.ru_utime.tv_sec - a.ru_utime.tv_sec) + (b.ru_utime.tv_usec - a.ru_utime.tv_usec) / 1e6
                   + (b.ru_stime.tv_sec - a.ru_stime.tv_sec) + (b.ru_stime.tv_usec - a.ru_stime.tv_usec) / 1e6;
        assert(cpu < 0.3);
        assert(r4.events.count == 1);   // a clean exit after ready is not a failure

        // A launcher that can't be run (not executable) -> failed, not an exception.
        NSString *nx = [NSTemporaryDirectory() stringByAppendingPathComponent:@"porthole-not-executable"];
        [@"#!/bin/sh\n" writeToFile:nx atomically:YES encoding:NSUTF8StringEncoding error:NULL];
        chmod([nx fileSystemRepresentation], 0644);
        PortholeLaunchSession *s5 = [[[PortholeLaunchSession alloc] initWithLauncher:nx arguments:@[]] autorelease];
        Rec *r5 = [[[Rec alloc] init] autorelease]; s5.delegate = r5; [s5 start];
        pump(^BOOL{ return r5.events.count >= 1; });
        assert(r5.events.count == 1 && [r5.events[0] hasPrefix:@"failed:"]);
        // ...and its readers finish rather than hold the session forever (only our reference remains).
        pump(^BOOL{ return [s5 retainCount] == 1; });
        assert([s5 retainCount] == 1);

        // Answering after the launcher closed its end: no SIGPIPE death.
        int p6[2], q6[2]; assert(pipe(p6) == 0 && pipe(q6) == 0);
        PortholeLaunchSession *s6 = [[[PortholeLaunchSession alloc] initWithReadFD:p6[0] writeFD:q6[1]] autorelease];
        close(q6[0]);
        [s6 answer:@"q" choice:@"Keep"];

        // A prepare that finishes says so, and its clean exit afterwards is not a failure.
        PortholeLaunchSession *s7 = [[[PortholeLaunchSession alloc] initWithLauncher:@"/bin/sh"
            arguments:@[@"-c", @"echo '{\"t\":\"prepared\"}'"]] autorelease];
        Rec *r7 = [[[Rec alloc] init] autorelease]; s7.delegate = r7; [s7 start];
        pump(^BOOL{ return r7.events.count >= 1; });
        pump(^BOOL{ return r7.events.count >= 2; });   // give a wrongful "stopped" report time to arrive
        assert(r7.events.count == 1 && [r7.events[0] isEqualToString:@"prepared"]);

        // A routine step says so; a step without the flag, or with a flag that isn't a boolean, is not routine.
        int p8[2], q8[2]; assert(pipe(p8) == 0 && pipe(q8) == 0);
        PortholeLaunchSession *s8 = [[[PortholeLaunchSession alloc] initWithReadFD:p8[0] writeFD:q8[1]] autorelease];
        Rec *r8 = [[[Rec alloc] init] autorelease]; s8.delegate = r8; [s8 start];
        put(p8[1], "{\"t\":\"step\",\"text\":\"Checking\",\"routine\":true}\n{\"t\":\"step\",\"text\":\"Downloading\"}\n");
        put(p8[1], "{\"t\":\"step\",\"text\":\"Odd\",\"routine\":\"yes\"}\n");
        pump(^BOOL{ return r8.events.count >= 3; });
        assert([r8.events[0] isEqualToString:@"routine:Checking"]);
        assert([r8.events[1] isEqualToString:@"step:Downloading"]);
        assert([r8.events[2] isEqualToString:@"step:Odd"]);

        hold_ends_on_ready(); hold_ends_on_ask(); hold_ends_on_quiet(); hold_ends_on_a_work_step();
        hold_reads_a_line_split_across_writes(); hold_times_out(); hold_partial_line_completes_after_start();
        hold_sees_eof(); ready_then_eof_reports_no_failure(); silent_exit_during_hold_still_fails();

        printf("test_launch_wire: OK\n");
    }
    return 0;
}
