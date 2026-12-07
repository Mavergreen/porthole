#import "PortholePCMStream.h"
#import <pthread.h>

enum {
    SampleRate = 48000,
    FramesPerBuffer = SampleRate / 50,
    PlaybackFrameBytes = 4,
    CaptureFrameBytes = 2,
    QueueBufferCount = 4,
    CaptureCapacity = QueueBufferCount * FramesPerBuffer * CaptureFrameBytes,
    // Playback is fed from a jitter buffer, never straight from the wire: the guest's sound
    // arrives in bursts, and a queue fed only on arrival played every late chunk as a gap and
    // dropped every early one. It starts once 60 ms are waiting, plays silence when it runs dry,
    // and drops the oldest sound past 300 ms, so a stall can't leave it running late for good.
    PlaybackPreroll = SampleRate * 60 / 1000 * PlaybackFrameBytes,
    PlaybackCapacity = SampleRate * 300 / 1000 * PlaybackFrameBytes,
};

@implementation PortholePCMStream {
    NSString *_uid;
    BOOL _input;
    BOOL _started;
    AudioQueueRef _queue;
    AudioQueueBufferRef _buffers[QueueBufferCount];
    pthread_mutex_t _mutex;
    uint8_t _playback[PlaybackCapacity];
    NSUInteger _playbackLength;
    uint8_t _capture[CaptureCapacity];
    NSUInteger _captureLength;
}

- (instancetype)initForInput:(BOOL)input deviceUID:(NSString *)uid {
    if ((self = [super init])) {
        _input = input;
        _uid = [uid copy];
        pthread_mutex_init(&_mutex, NULL);
    }
    return self;
}

static void ReleasedBuffer(void *context, AudioQueueRef queue, AudioQueueBufferRef buffer) {
    [(PortholePCMStream *)context refillPlaybackBuffer:buffer];
    AudioQueueEnqueueBuffer(queue, buffer, 0, NULL);
}

static void CapturedBuffer(void *context, AudioQueueRef queue, AudioQueueBufferRef buffer,
                           const AudioTimeStamp *time, UInt32 packetCount,
                           const AudioStreamPacketDescription *descriptions) {
    [(PortholePCMStream *)context saveCaptureBuffer:buffer];
    AudioQueueEnqueueBuffer(queue, buffer, 0, NULL);
}

- (OSStatus)open {
    if (_queue) return noErr;
    // Both default and named routes are resolved to a concrete UID by the
    // owner. A missing device must never open a different physical input.
    if (!_uid.length) return kAudioQueueErr_InvalidDevice;
    UInt32 frameBytes = _input ? CaptureFrameBytes : PlaybackFrameBytes;
    AudioStreamBasicDescription format = {
        .mSampleRate = SampleRate,
        .mFormatID = kAudioFormatLinearPCM,
        .mFormatFlags = kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
        .mBytesPerPacket = frameBytes,
        .mFramesPerPacket = 1,
        .mBytesPerFrame = frameBytes,
        .mChannelsPerFrame = frameBytes / sizeof(int16_t),
        .mBitsPerChannel = 16,
    };
    OSStatus status = _input
        ? AudioQueueNewInput(&format, CapturedBuffer, self, NULL, NULL, 0, &_queue)
        : AudioQueueNewOutput(&format, ReleasedBuffer, self, NULL, NULL, 0, &_queue);
    if (status != noErr) return status;
    CFStringRef uid = (CFStringRef)_uid;
    status = AudioQueueSetProperty(_queue, kAudioQueueProperty_CurrentDevice, &uid, sizeof(uid));
    for (NSUInteger i = 0; status == noErr && i < QueueBufferCount; i++) {
        status = AudioQueueAllocateBuffer(_queue, FramesPerBuffer * frameBytes, &_buffers[i]);
        if (status == noErr && _input)
            status = AudioQueueEnqueueBuffer(_queue, _buffers[i], 0, NULL);
    }
    if (status == noErr && _input) {
        status = AudioQueueStart(_queue, NULL);
        _started = status == noErr;
    }
    if (status != noErr) [self close];
    return status;
}

// Fills a queue buffer from the jitter buffer, with silence for what hasn't arrived.
- (void)refillPlaybackBuffer:(AudioQueueBufferRef)buffer {
    NSUInteger size = MIN(buffer->mAudioDataBytesCapacity, FramesPerBuffer * PlaybackFrameBytes);
    pthread_mutex_lock(&_mutex);
    NSUInteger length = MIN(size, _playbackLength);
    memcpy(buffer->mAudioData, _playback, length);
    _playbackLength -= length;
    memmove(_playback, _playback + length, _playbackLength);
    pthread_mutex_unlock(&_mutex);
    memset((uint8_t *)buffer->mAudioData + length, 0, size - length);
    buffer->mAudioDataByteSize = (UInt32)size;
}

- (BOOL)writePlaybackBytes:(const void *)bytes length:(NSUInteger)length {
    if (!_queue || _input || !bytes || !length || length % PlaybackFrameBytes ||
        length > FramesPerBuffer * PlaybackFrameBytes) return NO;
    pthread_mutex_lock(&_mutex);
    if (_playbackLength + length > PlaybackCapacity) {
        NSUInteger retained = PlaybackCapacity - length;
        memmove(_playback, _playback + _playbackLength - retained, retained);
        _playbackLength = retained;
    }
    memcpy(_playback + _playbackLength, bytes, length);
    _playbackLength += length;
    BOOL ready = _playbackLength >= PlaybackPreroll;
    pthread_mutex_unlock(&_mutex);
    if (_started || !ready) return YES;
    OSStatus status = noErr;
    for (NSUInteger i = 0; status == noErr && i < QueueBufferCount; i++) {
        [self refillPlaybackBuffer:_buffers[i]];
        status = AudioQueueEnqueueBuffer(_queue, _buffers[i], 0, NULL);
    }
    _started = status == noErr && AudioQueueStart(_queue, NULL) == noErr;
    if (!_started) [self close];
    return _started;
}

- (void)saveCaptureBuffer:(AudioQueueBufferRef)buffer {
    NSUInteger length = MIN(buffer->mAudioDataByteSize, buffer->mAudioDataBytesCapacity);
    length -= length % CaptureFrameBytes;
    if (!length || length > CaptureCapacity || pthread_mutex_trylock(&_mutex) != 0) return;
    if (_captureLength + length > CaptureCapacity) {
        NSUInteger retained = CaptureCapacity - length;
        memmove(_capture, _capture + _captureLength - retained, retained);
        _captureLength = retained;
    }
    memcpy(_capture + _captureLength, buffer->mAudioData, length);
    _captureLength += length;
    pthread_mutex_unlock(&_mutex);
}

- (NSUInteger)readCaptureBytes:(void *)bytes capacity:(NSUInteger)capacity {
    if (!_queue || !_input || !bytes) return 0;
    pthread_mutex_lock(&_mutex);
    NSUInteger length = MIN(capacity - capacity % CaptureFrameBytes, _captureLength);
    memcpy(bytes, _capture, length);
    _captureLength -= length;
    memmove(_capture, _capture + length, _captureLength);
    pthread_mutex_unlock(&_mutex);
    return length;
}

- (void)close {
    if (!_queue) return;
    AudioQueueStop(_queue, true);
    // Immediate disposal waits for queue callbacks before clearing their buffers.
    AudioQueueDispose(_queue, true);
    _queue = NULL;
    _started = NO;
    memset(_buffers, 0, sizeof(_buffers));
    _playbackLength = 0;
    memset(_capture, 0, sizeof(_capture));
    _captureLength = 0;
}

- (void)dealloc {
    [self close];
    [_uid release];
    pthread_mutex_destroy(&_mutex);
    [super dealloc];
}
@end
