#import <Foundation/Foundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import "PortholePCMStream.h"

#define REQUIRE(expr) do { if (!(expr)) { NSLog(@"Failed line %d: %s", __LINE__, #expr); exit(1); } } while (0)

static AudioQueueOutputCallback outputCallback;
static AudioQueueInputCallback inputCallback;
static id callbackContext;
static AudioQueueBufferRef buffers[8];
static NSUInteger count, allocated, started, disposed;
static NSString *boundUID;
static BOOL rejectUID;

OSStatus AudioQueueNewOutput(const AudioStreamBasicDescription *format, AudioQueueOutputCallback callback,
        void *context, CFRunLoopRef loop, CFStringRef mode, UInt32 flags, AudioQueueRef *queue) {
    REQUIRE(format->mSampleRate == 48000 && format->mChannelsPerFrame == 2 && format->mBytesPerFrame == 4);
    outputCallback = callback;
    callbackContext = context;
    *queue = (AudioQueueRef)&outputCallback;
    return noErr;
}

OSStatus AudioQueueNewInput(const AudioStreamBasicDescription *format, AudioQueueInputCallback callback,
        void *context, CFRunLoopRef loop, CFStringRef mode, UInt32 flags, AudioQueueRef *queue) {
    REQUIRE(format->mSampleRate == 48000 && format->mChannelsPerFrame == 1 && format->mBytesPerFrame == 2);
    inputCallback = callback;
    callbackContext = context;
    *queue = (AudioQueueRef)&inputCallback;
    return noErr;
}

OSStatus AudioQueueSetProperty(AudioQueueRef queue, AudioQueuePropertyID info, const void *value, UInt32 size) {
    REQUIRE(info == kAudioQueueProperty_CurrentDevice && size == sizeof(CFStringRef));
    [boundUID release];
    boundUID = [*(NSString * const *)value copy];
    return rejectUID ? kAudioQueueErr_InvalidDevice : noErr;
}

OSStatus AudioQueueAllocateBuffer(AudioQueueRef queue, UInt32 size, AudioQueueBufferRef *out) {
    REQUIRE(allocated < 8);
    AudioQueueBuffer buffer = { .mAudioDataBytesCapacity = size, .mAudioData = calloc(1, size) };
    AudioQueueBufferRef copy = malloc(sizeof(buffer));
    memcpy(copy, &buffer, sizeof(buffer));
    buffers[allocated++] = copy;
    *out = copy;
    return noErr;
}

OSStatus AudioQueueEnqueueBuffer(AudioQueueRef queue, AudioQueueBufferRef buffer,
        UInt32 packets, const AudioStreamPacketDescription *descriptions) {
    REQUIRE(packets == 0 && descriptions == NULL);
    count++;
    return noErr;
}

OSStatus AudioQueueStart(AudioQueueRef queue, const AudioTimeStamp *time) {
    started++;
    return noErr;
}

OSStatus AudioQueueStop(AudioQueueRef queue, Boolean immediately) {
    REQUIRE(immediately);
    return noErr;
}

OSStatus AudioQueueDispose(AudioQueueRef queue, Boolean immediately) {
    REQUIRE(immediately);
    for (NSUInteger i = 0; i < allocated; i++) {
        free(buffers[i]->mAudioData);
        free(buffers[i]);
    }
    allocated = 0;
    disposed++;
    return noErr;
}

int main(void) {
    @autoreleasepool {
        PortholePCMStream *output = [[PortholePCMStream alloc] initForInput:NO deviceUID:@"speaker"];
        uint8_t stereo[3840] = {1, 2, 3, 4};
        REQUIRE(![output writePlaybackBytes:stereo length:sizeof(stereo)]);
        REQUIRE(allocated == 0 && started == 0);
        REQUIRE([output open] == noErr && [boundUID isEqualToString:@"speaker"] && started == 0);
        REQUIRE(![output writePlaybackBytes:stereo length:1]);
        // Nothing plays until 60 ms are waiting: two 20 ms chunks don't start it, a third does,
        // and every queue buffer goes in at once, the last one silent.
        REQUIRE([output writePlaybackBytes:stereo length:sizeof(stereo)] && started == 0);
        REQUIRE([output writePlaybackBytes:stereo length:sizeof(stereo)] && started == 0);
        REQUIRE([output writePlaybackBytes:stereo length:sizeof(stereo)] && started == 1);
        REQUIRE(count == allocated && allocated == 4);
        REQUIRE(memcmp(stereo, buffers[0]->mAudioData, sizeof(stereo)) == 0);
        REQUIRE(buffers[3]->mAudioDataByteSize == sizeof(stereo) && ((uint8_t *)buffers[3]->mAudioData)[0] == 0);
        // Running dry plays silence and keeps the queue going.
        memset(buffers[0]->mAudioData, 9, sizeof(stereo));
        outputCallback(callbackContext, (AudioQueueRef)&outputCallback, buffers[0]);
        REQUIRE(count == 5 && ((uint8_t *)buffers[0]->mAudioData)[0] == 0);
        // Arrivals are never refused while it plays; past 300 ms the oldest goes, the newest stays.
        for (uint8_t i = 1; i <= 20; i++) {
            memset(stereo, i, sizeof(stereo));
            REQUIRE([output writePlaybackBytes:stereo length:sizeof(stereo)]);
        }
        REQUIRE(started == 1);
        outputCallback(callbackContext, (AudioQueueRef)&outputCallback, buffers[1]);
        REQUIRE(((uint8_t *)buffers[1]->mAudioData)[0] == 6);   // 15 chunks of 20 ms kept: 6..20
        [output close];
        [output release];
        REQUIRE(disposed == 1);

        PortholePCMStream *input = [[PortholePCMStream alloc] initForInput:YES deviceUID:@"microphone"];
        REQUIRE(started == 1);
        rejectUID = YES;
        REQUIRE([input open] == kAudioQueueErr_InvalidDevice && started == 1 && disposed == 2);
        rejectUID = NO;
        REQUIRE([input open] == noErr && started == 2 && [boundUID isEqualToString:@"microphone"]);
        AudioQueueBufferRef buffer = buffers[0];
        UInt32 chunk = buffer->mAudioDataBytesCapacity;
        buffer->mAudioDataByteSize = chunk;
        UInt32 initial = (UInt32)count;
        for (NSUInteger i = 0; i < 12; i++) {
            memset(buffer->mAudioData, (int)i, chunk);
            inputCallback(callbackContext, (AudioQueueRef)&inputCallback, buffer, NULL, 0, NULL);
        }
        REQUIRE(count == initial + 12);
        uint8_t mono[1920];
        REQUIRE([input readCaptureBytes:mono capacity:sizeof(mono)] == sizeof(mono));
        REQUIRE(mono[0] > 0 && mono[0] <= 11);
        [input close];
        REQUIRE([input readCaptureBytes:mono capacity:sizeof(mono)] == 0);
        [input release];
        [boundUID release];
        REQUIRE(allocated == 0 && disposed == 3);
    }
    return 0;
}
