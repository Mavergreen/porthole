#import "PortholeAudioPlayer.h"
#import <AudioToolbox/AudioToolbox.h>
#import <pthread.h>
#import <mach/mach_time.h>

// Streaming MP3 player: AudioFileStream parses the incoming MP3 bytes into audio
// packets; we pack those into a small pool of AudioQueue buffers and enqueue them for
// playback. A mutex recycles buffers between the main-thread feed (playChunk)
// and AudioQueue callbacks. A full pool drops incoming packets; it never waits on UI.
#define NUM_BUFFERS 12
#define BUFFER_SIZE 16384
#define MAX_PACKET_DESCS 512
// Twelve full buffers hold seconds of audio, so a pool that stays full while Core Audio returns
// nothing for this long is a stalled queue (a device change or wedge mid-call), not backpressure.
#define STALL_SECONDS 3.0

static double PortholeAudioNow(void) {
    static mach_timebase_info_data_t tb;
    if (!tb.denom) mach_timebase_info(&tb);
    return (double)mach_absolute_time() * tb.numer / tb.denom / 1e9;
}

// Errors on this path were silently swallowed, which hid why "video with sound" stayed
// mute. Log OSStatus failures always; verbose lifecycle only under PORTHOLE_WIRELOG.
static inline BOOL PortholeAudioVerbose(void) { static int v = -1; if (v < 0) v = getenv("PORTHOLE_WIRELOG") ? 1 : 0; return v; }
#define PortholeAudioErr(st, what) do { OSStatus _s = (st); if (_s != noErr) NSLog(@"[AUDIO] %s failed: %d", (what), (int)_s); } while (0)

@implementation PortholeAudioPlayer {
    AudioFileStreamID _stream;
    AudioQueueRef _queue;
    AudioStreamBasicDescription _fmt;
    AudioQueueBufferRef _buffers[NUM_BUFFERS];
    BOOL _inuse[NUM_BUFFERS];
    int _fill;                       // index of the buffer we're filling
    size_t _bytesFilled;             // bytes used in the fill buffer
    int _packetsFilled;              // packet descs used in the fill buffer
    AudioStreamPacketDescription _descs[MAX_PACKET_DESCS];
    NSString *_outputDeviceUID;
    BOOL _outputAvailable;
    BOOL _hasFormat;
    BOOL _attemptedQueue;
    BOOL _started;
    BOOL _tornDown;
    pthread_mutex_t _mx;
    BOOL _poolFull;
    double (*_clock)(void);
    double _lastProgress;            // last time Core Audio returned a buffer or the queue was built
}

- (instancetype)init {
    if ((self = [super init])) {
        pthread_mutex_init(&_mx, NULL);
        _fill = -1;
        _outputAvailable = YES;
        _clock = PortholeAudioNow;
        [self openStream];
    }
    return self;
}

- (void)openStream {
    // (void *)self as the client data -- MRR, so a plain pointer (no ARC bridging).
    AudioFileStreamOpen((void *)self, PortholeAudio_property, PortholeAudio_packets,
                        kAudioFileMP3Type, &_stream);
}

// ---- AudioFileStream callbacks ----

static void PortholeAudio_property(void *ctx, AudioFileStreamID sid,
                                 AudioFileStreamPropertyID prop, UInt32 *flags) {
    PortholeAudioPlayer *self = (PortholeAudioPlayer *)ctx;
    if (prop == kAudioFileStreamProperty_ReadyToProducePackets)
        [self updateFormat];
}

static void PortholeAudio_packets(void *ctx, UInt32 nbytes, UInt32 npackets,
                                const void *data, AudioStreamPacketDescription *descs) {
    PortholeAudioPlayer *self = (PortholeAudioPlayer *)ctx;
    [self gotPackets:npackets bytes:nbytes data:data descs:descs];
}

// ---- queue setup ----

- (void)updateFormat {
    UInt32 size = sizeof(_fmt);
    OSStatus status = AudioFileStreamGetProperty(_stream, kAudioFileStreamProperty_DataFormat, &size, &_fmt);
    PortholeAudioErr(status, "GetProperty(DataFormat)");
    _hasFormat = status == noErr;
}

- (void)buildQueue {
    if (_queue || !_outputAvailable || !_hasFormat || _attemptedQueue) return;
    _attemptedQueue = YES;
    OSStatus status = AudioQueueNewOutput(&_fmt, PortholeAudio_bufferDone, (void *)self, NULL, NULL, 0, &_queue);
    if (status != noErr) { PortholeAudioErr(status, "AudioQueueNewOutput"); _queue = NULL; return; }
    if (_outputDeviceUID) {
        CFStringRef uid = (CFStringRef)_outputDeviceUID;
        status = AudioQueueSetProperty(_queue, kAudioQueueProperty_CurrentDevice, &uid, sizeof(uid));
        if (status != noErr) {
            PortholeAudioErr(status, "SetProperty(CurrentDevice)");
            [self discardQueue];
            return;
        }
    }
    for (int i = 0; i < NUM_BUFFERS; i++) {
        status = AudioQueueAllocateBuffer(_queue, BUFFER_SIZE, &_buffers[i]);
        if (status != noErr) {
            PortholeAudioErr(status, "AudioQueueAllocateBuffer");
            [self discardQueue];
            return;
        }
    }
    pthread_mutex_lock(&_mx);
    _lastProgress = _clock();
    pthread_mutex_unlock(&_mx);
    if (PortholeAudioVerbose())
        NSLog(@"[AUDIO] queue built: %u Hz, %u ch, ready to play",
              (unsigned)_fmt.mSampleRate, (unsigned)_fmt.mChannelsPerFrame);
}

static void PortholeAudio_bufferDone(void *ctx, AudioQueueRef q, AudioQueueBufferRef buf) {
    PortholeAudioPlayer *self = (PortholeAudioPlayer *)ctx;
    [self recycle:buf];
}

- (void)recycle:(AudioQueueBufferRef)buf {
    pthread_mutex_lock(&_mx);
    for (int i = 0; i < NUM_BUFFERS; i++) {
        if (_buffers[i] == buf) { _inuse[i] = NO; break; }
    }
    _lastProgress = _clock();
    pthread_mutex_unlock(&_mx);
}

// ---- feed path ----

- (void)playChunk:(NSData *)mp3 {
    if (!_stream || _tornDown || mp3.length == 0) return;
    AudioFileStreamParseBytes(_stream, (UInt32)mp3.length, mp3.bytes, 0);
    // A short sound may never fill a 16KB buffer, and a live stream may go
    // quiet without sending another chunk. Submit every complete parsed packet
    // now; AudioFileStream retains any incomplete encoded frame for next time.
    [self enqueueFillBuffer];
}

// Main-thread producer only; the callback merely returns buffers to this pool.
- (BOOL)acquireFillBuffer {
    if (_fill >= 0) return YES;
    pthread_mutex_lock(&_mx);
    for (int i = 0; i < NUM_BUFFERS; i++) {
        if (!_inuse[i]) { _fill = i; break; }
    }
    double idle = _clock() - _lastProgress;
    pthread_mutex_unlock(&_mx);
    if (_fill >= 0) { _poolFull = NO; return YES; }
    if (idle > STALL_SECONDS) {
        NSLog(@"[AUDIO] playback stalled for %.0fs (%@); rebuilding the audio queue", idle, [self queueState]);
        [self discardQueue];
        _attemptedQueue = NO;
        [self buildQueue];
        if (!_queue) return NO;
        _fill = 0;
        return YES;
    }
    // Live audio must not fall behind. A burst (the viewer was throttled, or the stream
    // hiccuped) would otherwise leave the pool full for good, since audio keeps arriving
    // exactly as fast as it plays. Drop the queued backlog and play the newest audio.
    if (!_poolFull) {
        NSLog(@"[AUDIO] playback fell behind (%@, %.1fs since a buffer returned); flushing queued audio",
              [self queueState], idle);
        _poolFull = YES;
        AudioQueueReset(_queue);   // returns every queued buffer through the callback
        return [self acquireFillBuffer];
    }
    return NO;
}

- (NSString *)queueState {
    UInt32 running = 0, size = sizeof(running);
    OSStatus status = AudioQueueGetProperty(_queue, kAudioQueueProperty_IsRunning, &running, &size);
    return [NSString stringWithFormat:@"running=%@ device=%@",
            status == noErr ? (running ? @"yes" : @"no") : [NSString stringWithFormat:@"error %d", (int)status],
            _outputDeviceUID ?: @"default"];
}

- (void)gotPackets:(UInt32)npackets bytes:(UInt32)nbytes data:(const void *)data
             descs:(AudioStreamPacketDescription *)descs {
    [self buildQueue];
    if (!_queue) return;
    for (UInt32 i = 0; i < npackets; i++) {
        SInt64 off = descs[i].mStartOffset;
        UInt32 plen = descs[i].mDataByteSize;
        if (plen > BUFFER_SIZE) continue;
        if (![self acquireFillBuffer]) return;
        // If this packet won't fit in the current fill buffer (or the desc table is
        // full), ship the current buffer and grab a fresh one.
        if (_bytesFilled + plen > BUFFER_SIZE || _packetsFilled >= MAX_PACKET_DESCS) {
            [self enqueueFillBuffer];
            if (![self acquireFillBuffer]) return;
        }
        AudioQueueBufferRef b = _buffers[_fill];
        memcpy((uint8_t *)b->mAudioData + _bytesFilled, (const uint8_t *)data + off, plen);
        _descs[_packetsFilled] = descs[i];
        _descs[_packetsFilled].mStartOffset = (SInt64)_bytesFilled;
        _bytesFilled += plen;
        _packetsFilled += 1;
    }
}

- (void)enqueueFillBuffer {
    if (!_queue || _fill < 0 || _bytesFilled == 0) return;
    int submittedIndex = _fill;
    AudioQueueBufferRef b = _buffers[submittedIndex];
    b->mAudioDataByteSize = (UInt32)_bytesFilled;
    // Mark BEFORE enqueue/start: Core Audio can complete a buffer before either
    // call returns. Marking afterward loses that completion and strands the slot.
    pthread_mutex_lock(&_mx);
    _inuse[submittedIndex] = YES;
    pthread_mutex_unlock(&_mx);
    OSStatus status = AudioQueueEnqueueBuffer(_queue, b, _packetsFilled, _descs);
    PortholeAudioErr(status, "EnqueueBuffer");
    if (status != noErr) {
        pthread_mutex_lock(&_mx);
        _inuse[submittedIndex] = NO;
        pthread_mutex_unlock(&_mx);
    } else if (!_started) {
        status = AudioQueueStart(_queue, NULL);
        PortholeAudioErr(status, "AudioQueueStart");
        _started = status == noErr;
        if (_started && PortholeAudioVerbose()) NSLog(@"[AUDIO] playback started");
    }
    _fill = -1;
    _bytesFilled = 0;
    _packetsFilled = 0;
}

- (void)discardQueue {
    if (_queue) {
        AudioQueueStop(_queue, true);
        AudioQueueDispose(_queue, true);
        _queue = NULL;
    }
    for (int i = 0; i < NUM_BUFFERS; i++) { _buffers[i] = NULL; _inuse[i] = NO; }
    _fill = -1;
    _poolFull = NO;
    _bytesFilled = 0;
    _packetsFilled = 0;
    _started = NO;
}

- (void)setOutputDeviceUID:(NSString *)uid available:(BOOL)available {
    if ((_outputDeviceUID == uid || [_outputDeviceUID isEqualToString:uid]) && _outputAvailable == available) return;
    [self discardQueue];
    [_outputDeviceUID release];
    _outputDeviceUID = [uid copy];
    _outputAvailable = available;
    _attemptedQueue = NO;
}

- (void)setClockForTesting:(double (*)(void))clock {
    pthread_mutex_lock(&_mx);
    _clock = clock;
    _lastProgress = clock();
    pthread_mutex_unlock(&_mx);
}

- (void)reset {
    _tornDown = YES;
    [self discardQueue];
    if (_stream) { AudioFileStreamClose(_stream); _stream = NULL; }
    _hasFormat = NO;
    _attemptedQueue = NO;
    _tornDown = NO;
    [self openStream];
}

- (void)dealloc {
    [self discardQueue];
    if (_stream) AudioFileStreamClose(_stream);
    [_outputDeviceUID release];
    pthread_mutex_destroy(&_mx);
    [super dealloc];
}
@end
