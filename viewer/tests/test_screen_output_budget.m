// A pipe that is always readable must not monopolize the Cocoa thread. Replace
// just read() at the process boundary; run the real coordinator, timers and child.
#ifndef PORTHOLE_DELIVERY_SOURCE
#define PORTHOLE_DELIVERY_SOURCE "../src/PortholeScreenStateDelivery.m"
#endif
#define read PortholeFloodRead
#include PORTHOLE_DELIVERY_SOURCE
#undef read
#import "PortholeHostScreenState.h"
#include <assert.h>

static double floodUntil;
ssize_t PortholeFloodRead(int fd, void *buf, size_t count) {
    (void)fd; (void)count;
    if ([NSProcessInfo processInfo].systemUptime >= floodUntil) { errno = EAGAIN; return -1; }
    ((char *)buf)[0] = 'x'; return 1;
}
int main(void) {
    @autoreleasepool {
        PortholeScreenStateDelivery *d = [[[PortholeScreenStateDelivery alloc]
            initWithCommand:@"/bin/sh" arguments:@[@"-c", @"sleep 1", @"--"] timeout:0.1 retryDelay:0.02] autorelease];
        double start = [NSProcessInfo processInfo].systemUptime;
        floodUntil = start + 0.4;
        __block double acknowledgedAt = 0;
        PortholeScreenSleepGate *gate = [[[PortholeScreenSleepGate alloc]
            initWithDelivery:d deadline:0.05 acknowledge:^(long token) {
                (void)token; acknowledgedAt = [NSProcessInfo processInfo].systemUptime;
            }] autorelease];
        [d sessionReady]; [gate willSleep:1];
        while (!acknowledgedAt && [NSProcessInfo processInfo].systemUptime < start + 1)
            [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.005]];
        [gate stop]; [d stop];
        assert(acknowledgedAt > start && acknowledgedAt - start < 0.2);
        puts("screen output budget: OK");
    }
}
