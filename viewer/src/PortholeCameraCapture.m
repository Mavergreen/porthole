#import "PortholeCameraCapture.h"
#import <AVFoundation/AVFoundation.h>

static NSData *CopyRows(NSMutableData *frame, size_t offset, const uint8_t *source, size_t stride,
                        size_t rowBytes, size_t rows) {
    uint8_t *destination = (uint8_t *)frame.mutableBytes + offset;
    for (size_t row = 0; row < rows; row++)
        memcpy(destination + row * rowBytes, source + row * stride, rowBytes);
    return frame;
}

NSData *PortholeCopyCameraFrame(CVPixelBufferRef pixels) {
    const size_t width = PortholeCameraWidth, height = PortholeCameraHeight;
    if (!pixels || CVPixelBufferGetWidth(pixels) != width || CVPixelBufferGetHeight(pixels) != height)
        return nil;
    OSType format = CVPixelBufferGetPixelFormatType(pixels);
    BOOL bgra = format == kCVPixelFormatType_32BGRA && !CVPixelBufferIsPlanar(pixels);
    BOOL nv12 = format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange &&
                CVPixelBufferIsPlanar(pixels) && CVPixelBufferGetPlaneCount(pixels) == 2;
    if (bgra && CVPixelBufferGetBytesPerRow(pixels) < width * 4) return nil;
    if (nv12 && (CVPixelBufferGetBytesPerRowOfPlane(pixels, 0) < width ||
                 CVPixelBufferGetBytesPerRowOfPlane(pixels, 1) < width ||
                 CVPixelBufferGetHeightOfPlane(pixels, 1) != height / 2)) return nil;
    if (!(bgra || nv12) || CVPixelBufferLockBaseAddress(pixels, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess)
        return nil;
    NSMutableData *frame = nil;
    if (bgra && CVPixelBufferGetBaseAddress(pixels)) {
        frame = [[NSMutableData alloc] initWithLength:width * 4 * height];
        CopyRows(frame, 0, CVPixelBufferGetBaseAddress(pixels), CVPixelBufferGetBytesPerRow(pixels), width * 4, height);
    } else if (nv12 && CVPixelBufferGetBaseAddressOfPlane(pixels, 0) && CVPixelBufferGetBaseAddressOfPlane(pixels, 1)) {
        frame = [[NSMutableData alloc] initWithLength:width * height * 3 / 2];
        CopyRows(frame, 0, CVPixelBufferGetBaseAddressOfPlane(pixels, 0),
                 CVPixelBufferGetBytesPerRowOfPlane(pixels, 0), width, height);
        CopyRows(frame, width * height, CVPixelBufferGetBaseAddressOfPlane(pixels, 1),
                 CVPixelBufferGetBytesPerRowOfPlane(pixels, 1), width, height / 2);
    }
    CVPixelBufferUnlockBaseAddress(pixels, kCVPixelBufferLock_ReadOnly);
    return frame;
}

NSDictionary *PortholeCameraOutputSettings(BOOL nv12) {
    OSType format = nv12 ? kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange : kCVPixelFormatType_32BGRA;
    return @{(NSString *)kCVPixelBufferPixelFormatTypeKey : @(format),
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

- (BOOL)openCameraUID:(NSString *)uid nv12:(BOOL)nv12 error:(NSError **)error {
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
    output.videoSettings = PortholeCameraOutputSettings(nv12);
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
        // Most of a frame period, not all of it: a camera at exactly the bridge's rate delivers
        // frames a hair early as often as late, and a full period dropped every other one.
        _nextFrame = now + 0.75 / PortholeCameraFPS;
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
