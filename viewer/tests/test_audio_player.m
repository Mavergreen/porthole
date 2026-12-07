#import <Foundation/Foundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import "PortholeAudioPlayer.h"
#include <signal.h>
#include <unistd.h>

// Exercise the real MP3 parser and player. Only the speaker/device boundary is
// replaced: collected queue buffers are exactly the encoded bytes submitted to
// Core Audio, and completion callbacks run when the test consumes them.
// Fixture: 0.235s MP3 of an 880Hz sine, GStreamer audiotestsrc num-buffers=8,
// samplesperbuffer=1024 ! audio/x-raw,rate=44100,channels=1 ! audioconvert !
// lamemp3enc target=bitrate bitrate=64 cbr=true (1880 bytes, below one fill buffer).
typedef struct {
    AudioQueueOutputCallback callback;
    void *context;
    AudioQueueBufferRef allocated[12];
    AudioQueueBufferRef pending[12];
    int allocatedCount, pendingCount;
    BOOL started;
} TestQueue;
static NSMutableData *submitted;
static int starts, enqueues;
static TestQueue *activeQueue;
static BOOL completeImmediately;
static NSString *queueDeviceUID;
static BOOL rejectRouting;
static int queuesCreated, queuesDisposed, resets;
static BOOL resetReturnsNothing;
static double fakeNow;
static double testClock(void) { return fakeNow; }
OSStatus AudioQueueSetProperty(AudioQueueRef queue, AudioQueuePropertyID property,
                               const void *data, UInt32 size) {
    if (property != kAudioQueueProperty_CurrentDevice || size != sizeof(CFStringRef)) abort();
    [queueDeviceUID release];
    queueDeviceUID = [*(NSString * const *)data copy];
    return rejectRouting ? kAudioQueueErr_InvalidDevice : noErr;
}
static void feedTimedOut(int sig) {
    const char message[] = "FAIL: audio feed blocked while completion callbacks were withheld\n";
    write(STDERR_FILENO, message, sizeof(message)-1); _exit(1);
}

OSStatus AudioQueueNewOutput(const AudioStreamBasicDescription *format,
        AudioQueueOutputCallback callback, void *context, CFRunLoopRef loop,
        CFStringRef mode, UInt32 flags, AudioQueueRef *outQueue) {
    TestQueue *q = calloc(1, sizeof(*q));
    q->callback = callback; q->context = context;
    activeQueue = q;
    queuesCreated++;
    *outQueue = (AudioQueueRef)q;
    return noErr;
}
OSStatus AudioQueueAllocateBuffer(AudioQueueRef queue, UInt32 capacity,
                                  AudioQueueBufferRef *outBuffer) {
    TestQueue *q = (TestQueue *)queue;
    AudioQueueBufferRef b = calloc(1, sizeof(*b));
    AudioQueueBuffer initial = { .mAudioDataBytesCapacity = capacity,
                                 .mAudioData = malloc(capacity) };
    memcpy(b, &initial, sizeof(initial));
    q->allocated[q->allocatedCount++] = b;
    *outBuffer = b;
    return noErr;
}
OSStatus AudioQueueEnqueueBuffer(AudioQueueRef queue, AudioQueueBufferRef buffer,
        UInt32 count, const AudioStreamPacketDescription *descs) {
    TestQueue *q = (TestQueue *)queue;
    if (!count || q->pendingCount >= 12) abort();
    for (UInt32 i = 0; i < count; i++) {
        if (descs[i].mStartOffset < 0 ||
            descs[i].mStartOffset + descs[i].mDataByteSize > buffer->mAudioDataByteSize) abort();
    }
    [submitted appendBytes:buffer->mAudioData length:buffer->mAudioDataByteSize];
    if (completeImmediately) q->callback(q->context, queue, buffer);
    else q->pending[q->pendingCount++] = buffer;
    enqueues++;
    return noErr;
}
OSStatus AudioQueueStart(AudioQueueRef queue, const AudioTimeStamp *time) {
    ((TestQueue *)queue)->started = YES;
    starts++;
    return noErr;
}
OSStatus AudioQueueStop(AudioQueueRef queue, Boolean immediate) { return noErr; }
// Core Audio returns every queued buffer through the output callback when a queue is reset.
OSStatus AudioQueueReset(AudioQueueRef queue) {
    TestQueue *q = (TestQueue *)queue;
    resets++;
    if (resetReturnsNothing) return noErr;
    while (q->pendingCount) q->callback(q->context, queue, q->pending[--q->pendingCount]);
    return noErr;
}
OSStatus AudioQueueGetProperty(AudioQueueRef queue, AudioQueuePropertyID property,
                               void *data, UInt32 *size) {
    if (property != kAudioQueueProperty_IsRunning || *size != sizeof(UInt32)) abort();
    *(UInt32 *)data = ((TestQueue *)queue)->started;
    return noErr;
}
OSStatus AudioQueueDispose(AudioQueueRef queue, Boolean immediate) {
    TestQueue *q = (TestQueue *)queue;
    for (int i = 0; i < q->allocatedCount; i++) {
        free(q->allocated[i]->mAudioData); free(q->allocated[i]);
    }
    free(q); activeQueue = NULL;
    queuesDisposed++;
    return noErr;
}

static void finishPlayback(void) {
    while (activeQueue && activeQueue->pendingCount) {
        AudioQueueBufferRef b = activeQueue->pending[--activeQueue->pendingCount];
        activeQueue->callback(activeQueue->context, (AudioQueueRef)activeQueue, b);
    }
}

#define CHECK(condition, message) do { if (!(condition)) { \
    fprintf(stderr, "FAIL: %s (enqueues=%d starts=%d bytes=%lu)\n", message, enqueues, starts, (unsigned long)submitted.length); \
    return 1; } } while (0)
int main(int argc, const char **argv) {
    @autoreleasepool {
        NSString *path = argc > 1 ? [NSString stringWithUTF8String:argv[1]] :
            [[[NSString stringWithUTF8String:__FILE__] stringByDeletingLastPathComponent]
                stringByAppendingPathComponent:@"fixtures/short-tone.mp3"];
        NSData *tone = [NSData dataWithContentsOfFile:path];
        CHECK(tone.length == 1880, "short MP3 fixture must load");
        submitted = [[NSMutableData alloc] init];
        PortholeAudioPlayer *player = [[PortholeAudioPlayer alloc] init];
        [player playChunk:tone];
        CHECK(enqueues > 0 && starts == 1 && submitted.length > 0,
              "a short MP3 must reach playback before any later chunk or reset");
        NSData *first = [submitted copy];
        CHECK([first isEqualToData:tone], "every short-sound packet must reach playback intact and exactly once");
        [player playChunk:[NSData data]];
        CHECK([submitted isEqualToData:first], "empty chunk cannot replay buffered audio");
        [player reset];
        CHECK([submitted isEqualToData:first], "reset cannot submit old audio again");
        [submitted setLength:0];
        [player playChunk:tone];
        CHECK(starts == 2 && [submitted isEqualToData:first],
              "a new stream after reset must play only its own packets once");
        [player reset];
        [submitted setLength:0];
        // Split through MP3 headers and payloads, and recycle more buffers than
        // the pool holds. No chunk boundary may drop or repeat a parsed packet.
        for (NSUInteger offset = 0; offset < tone.length; offset += 73) {
            NSUInteger length = MIN((NSUInteger)73, tone.length - offset);
            [player playChunk:[tone subdataWithRange:NSMakeRange(offset, length)]];
            finishPlayback();
        }
        CHECK([submitted isEqualToData:first], "fragmented MP3 must preserve all packet bytes in order");
        for (int i = 0; i < 24; i++) {
            [player playChunk:tone];
            finishPlayback();
        }
        CHECK(submitted.length == 25 * 1880, "continuous playback must recycle buffers without losing packets");
        // A stalled device cannot hold the Cocoa run loop waiting for a buffer.
        [player reset]; [submitted setLength:0];
        int before = enqueues;
        signal(SIGALRM, feedTimedOut); alarm(2);
        for (int i = 0; i < 13; i++) [player playChunk:tone];
        alarm(0);
        // Live audio must not fall behind: a burst that fills the pool flushes the backlog
        // so the newest audio plays now, instead of dropping it behind seconds of stale sound.
        CHECK(resets == 1 && enqueues - before == 13, "a full pool flushes queued audio and plays the newest chunk");
        CHECK(submitted.length == 13 * tone.length, "a flush drops only audio that was already queued");
        finishPlayback();
        [player playChunk:tone];
        CHECK(enqueues - before == 14 && resets == 1, "audio continues without another flush once buffers are free");
        finishPlayback();
        // Core Audio may complete before EnqueueBuffer returns. The buffer must
        // already be marked in flight, otherwise that completion is lost.
        [player reset]; completeImmediately = YES; before = enqueues;
        alarm(2);
        for (int i = 0; i < 30; i++) [player playChunk:tone];
        alarm(0); completeImmediately = NO;
        CHECK(enqueues - before == 30, "early completion cannot strand in-use buffer flags");
        // Route an active stream with no MP3 headers lost, then pause on unplug.
        [player setOutputDeviceUID:@"test-output" available:YES];
        [submitted setLength:0];
        [player playChunk:tone];
        CHECK([queueDeviceUID isEqual:@"test-output"] && [submitted isEqualToData:tone],
              "named output is bound before packet playback");
        [player setOutputDeviceUID:@"test-output" available:NO];
        [submitted setLength:0];
        [player playChunk:tone];
        CHECK(submitted.length == 0, "missing output stays silent");
        [player setOutputDeviceUID:@"different-output" available:YES];
        rejectRouting = YES;
        [player playChunk:tone];
        CHECK(submitted.length == 0, "rejected named binding must not play on another device");
        rejectRouting = NO;
        [player setOutputDeviceUID:@"test-output" available:YES];
        [player playChunk:tone];
        CHECK([queueDeviceUID isEqual:@"test-output"] && [submitted isEqualToData:tone],
              "playback resumes on the selected output");
        // Core Audio can stop returning buffers for good (a device stalls mid-call). Once no
        // buffer has come back for longer than the stall limit, rebuild the queue and play on.
        [player reset]; finishPlayback(); [player setClockForTesting:testClock];
        fakeNow = 1000; resetReturnsNothing = YES;
        for (int i = 0; i < 13; i++) [player playChunk:tone];
        int created = queuesCreated, disposed = queuesDisposed;
        fakeNow += 1;
        [player playChunk:tone];
        CHECK(queuesCreated == created, "a briefly full pool is backpressure, not a stall");
        fakeNow += 5;
        before = enqueues;
        [submitted setLength:0];
        [player playChunk:tone];
        CHECK(queuesDisposed == disposed + 1 && queuesCreated == created + 1,
              "a queue that returns no buffers past the stall limit is replaced");
        CHECK(enqueues - before == 1 && [submitted isEqualToData:tone] && starts > 0 && activeQueue->started,
              "playback resumes on the replacement queue with the new chunk");
        fakeNow += 5;
        finishPlayback();
        [player playChunk:tone];
        CHECK(queuesCreated == created + 1, "a queue that keeps returning buffers is never replaced");
        resetReturnsNothing = NO;
        [queueDeviceUID release];
        [player release]; [first release]; [submitted release];
        puts("PASS: short MP3 starts promptly and reset does not replay it");
    }
    return 0;
}
