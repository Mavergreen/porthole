#import "PortholeCameraCapture.h"
#import <AVFoundation/AVFoundation.h>

NSData *PortholeCopyCameraFrame(CVPixelBufferRef pixels) {
    size_t rowBytes = PortholeCameraWidth * 4;
    if (!pixels || CVPixelBufferIsPlanar(pixels) ||
        CVPixelBufferGetPixelFormatType(pixels) != kCVPixelFormatType_32BGRA ||
        CVPixelBufferGetWidth(pixels) != PortholeCameraWidth ||
        CVPixelBufferGetHeight(pixels) != PortholeCameraHeight ||
        CVPixelBufferGetBytesPerRow(pixels) < rowBytes ||
        CVPixelBufferLockBaseAddress(pixels, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess) return nil;
    const uint8_t *source = CVPixelBufferGetBaseAddress(pixels);
    NSMutableData *frame = nil;
    if (source) {
        frame = [[NSMutableData alloc] initWithLength:rowBytes * PortholeCameraHeight];
        uint8_t *destination = frame.mutableBytes;
        size_t stride = CVPixelBufferGetBytesPerRow(pixels);
        for (size_t row = 0; row < PortholeCameraHeight; row++)
            memcpy(destination + row * rowBytes, source + row * stride, rowBytes);
    }
    CVPixelBufferUnlockBaseAddress(pixels, kCVPixelBufferLock_ReadOnly);
    return frame;
}

NSDictionary *PortholeCameraOutputSettings(void) {
    return @{(NSString *)kCVPixelBufferPixelFormatTypeKey : @(kCVPixelFormatType_32BGRA),
             (NSString *)kCVPixelBufferWidthKey : @(PortholeCameraWidth),
             (NSString *)kCVPixelBufferHeightKey : @(PortholeCameraHeight)};
}

@interface PortholeCameraCapture () <AVCaptureVideoDataOutputSampleBufferDelegate>
@end

@implementation PortholeCameraCapture {
    AVCaptureSession *_session;
    AVCaptureVideoDataOutput *_output;
    dispatch_queue_t _frames;
    NSData *_latest;
    NSTimeInterval _nextFrame;
    NSTimeInterval _lastFrame;
}

- (BOOL)openCameraUID:(NSString *)uid error:(NSError **)error {
    [self close];
    AVCaptureDevice *device = uid.length ? [AVCaptureDevice deviceWithUniqueID:uid] : nil;
    if (![device hasMediaType:AVMediaTypeVideo]) {
        if (error) *error = [NSError errorWithDomain:AVFoundationErrorDomain code:AVErrorDeviceNotConnected userInfo:nil];
        return NO;
    }
    AVCaptureDeviceInput *input = [AVCaptureDeviceInput deviceInputWithDevice:device error:error];
    if (!input) return NO;
    AVCaptureSession *session = [[AVCaptureSession alloc] init];
    AVCaptureVideoDataOutput *output = [[AVCaptureVideoDataOutput alloc] init];
    output.videoSettings = PortholeCameraOutputSettings();
    output.alwaysDiscardsLateVideoFrames = YES;
    if (![session canAddInput:input]) {
        [output release];
        [session release];
        if (error) *error = [NSError errorWithDomain:AVFoundationErrorDomain code:AVErrorDeviceInUseByAnotherApplication userInfo:nil];
        return NO;
    }
    [session addInput:input];
    if (![session canSetSessionPreset:AVCaptureSessionPreset640x480] ||
        ![session canAddOutput:output]) {
        [output release];
        [session release];
        if (error) *error = [NSError errorWithDomain:AVFoundationErrorDomain code:AVErrorSessionConfigurationChanged userInfo:nil];
        return NO;
    }
    session.sessionPreset = AVCaptureSessionPreset640x480;
    [session addOutput:output];
    _session = session;
    _output = output;
    _frames = dispatch_queue_create("dev.mavergreen.porthole.camera-frames", DISPATCH_QUEUE_SERIAL);
    _lastFrame = [NSProcessInfo processInfo].systemUptime;
    [_output setSampleBufferDelegate:self queue:_frames];
    [_session startRunning];
    if (!_session.running) {
        [self close];
        if (error) *error = [NSError errorWithDomain:AVFoundationErrorDomain code:AVErrorSessionNotRunning userInfo:nil];
        return NO;
    }
    return YES;
}

- (void)captureOutput:(AVCaptureOutput *)output didOutputSampleBuffer:(CMSampleBufferRef)sample
       fromConnection:(AVCaptureConnection *)connection {
    (void)output;
    (void)connection;
    @autoreleasepool {
        NSTimeInterval now = [NSProcessInfo processInfo].systemUptime;
        if (now < _nextFrame) return;
        NSData *frame = PortholeCopyCameraFrame(CMSampleBufferGetImageBuffer(sample));
        if (!frame) return;
        _nextFrame = now + 1.0 / PortholeCameraFPS;
        @synchronized(self) {
            [_latest release];
            _latest = frame;
            _lastFrame = now;
        }
    }
}

- (NSData *)takeLatestFrame {
    @synchronized(self) {
        NSData *frame = [_latest autorelease];
        _latest = nil;
        return frame;
    }
}

- (BOOL)isStalled {
    if (!_session.running) return YES;
    @synchronized(self) {
        return [NSProcessInfo processInfo].systemUptime - _lastFrame > 5;
    }
}

- (void)close {
    if (!_session) return;
    [_output setSampleBufferDelegate:nil queue:NULL];
    [_session stopRunning];
    dispatch_sync(_frames, ^{});
    dispatch_release(_frames);
    [_output release];
    [_session release];
    _output = nil;
    _session = nil;
    _nextFrame = 0;
    _lastFrame = 0;
    [_latest release];
    _latest = nil;
}

- (void)dealloc {
    [self close];
    [super dealloc];
}
@end
