#import "PortholePCMStream.h"
#import <pthread.h>

enum {
    SampleRate = 48000,
    FramesPerBuffer = SampleRate / 50,
    PlaybackFrameBytes = 4,
    CaptureFrameBytes = 2,
    QueueBufferCount = 4,
    CaptureCapacity = QueueBufferCount * FramesPerBuffer * CaptureFrameBytes,
};

@implementation PortholePCMStream {
    NSString *_uid;
    BOOL _input;
    BOOL _started;
    AudioQueueRef _queue;
    AudioQueueBufferRef _buffers[QueueBufferCount];
    BOOL _queued[QueueBufferCount];
    pthread_mutex_t _mutex;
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
    [(PortholePCMStream *)context releasePlaybackBuffer:buffer];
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

- (void)releasePlaybackBuffer:(AudioQueueBufferRef)buffer {
    pthread_mutex_lock(&_mutex);
    for (NSUInteger i = 0; i < QueueBufferCount; i++) {
        if (_buffers[i] == buffer) {
            _queued[i] = NO;
            break;
        }
    }
    pthread_mutex_unlock(&_mutex);
}

- (BOOL)writePlaybackBytes:(const void *)bytes length:(NSUInteger)length {
    if (!_queue || _input || !bytes || !length || length % PlaybackFrameBytes ||
        length > FramesPerBuffer * PlaybackFrameBytes) return NO;
    AudioQueueBufferRef buffer = NULL;
    pthread_mutex_lock(&_mutex);
    for (NSUInteger i = 0; i < QueueBufferCount; i++) {
        if (!_queued[i]) {
            _queued[i] = YES;
            buffer = _buffers[i];
            break;
        }
    }
    pthread_mutex_unlock(&_mutex);
    if (!buffer) return NO;
    memcpy(buffer->mAudioData, bytes, length);
    buffer->mAudioDataByteSize = (UInt32)length;
    if (AudioQueueEnqueueBuffer(_queue, buffer, 0, NULL) != noErr) {
        [self releasePlaybackBuffer:buffer];
        return NO;
    }
    if (!_started) {
        _started = AudioQueueStart(_queue, NULL) == noErr;
        if (!_started) [self close];
    }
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
    memset(_queued, 0, sizeof(_queued));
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
