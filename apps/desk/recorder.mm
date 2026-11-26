// recorder.mm — writes frames drawn by the renderer, and the sound the Mac plays, to an H.264 movie.
#import "desk.h"

#import <AVFoundation/AVFoundation.h>
#import <CoreVideo/CoreVideo.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#include <atomic>

@interface DeskRecorderFrame ()
@property CVPixelBufferRef buffer;
@property CVMetalTextureRef wrapper;
@property CMTime stamp;
@end

@implementation DeskRecorderFrame
- (void)dealloc
{
    if (_wrapper) CFRelease(_wrapper);
    if (_buffer) CVPixelBufferRelease(_buffer);
}
@end

@interface DeskRecorder () <SCStreamOutput, SCStreamDelegate>
@end

@implementation DeskRecorder {
    AVAssetWriter *_writer;
    AVAssetWriterInput *_input, *_audio;
    AVAssetWriterInputPixelBufferAdaptor *_adaptor;
    CVMetalTextureCacheRef _cache;
    SCStream *_sound;
    dispatch_queue_t _queue; // everything about the writer happens there, in order
    NSMutableArray<DeskRecorderFrame *> *_waiting; // pictures the writer was not ready for
    std::atomic<int> _drawing;
    std::atomic<bool> _writing;
    CMTime _start;           // of the first picture: the movie begins there
    BOOL _started, _finished, _failed;
    int _width, _height;
}

- (instancetype)initWithDevice:(id<MTLDevice>)device path:(NSString *)path width:(int)width height:(int)height fps:(int)fps
{
    self = [super init];
    _path = [path copy];
    _width = width;
    _height = height;
    _queue = dispatch_queue_create("wmr.desk.recorder", DISPATCH_QUEUE_SERIAL);
    _waiting = [NSMutableArray array];
    NSError *error = nil;
    _writer = [AVAssetWriter assetWriterWithURL:[NSURL fileURLWithPath:path] fileType:AVFileTypeMPEG4 error:&error];
    NSDictionary *settings = @{
        AVVideoCodecKey : AVVideoCodecTypeH264,
        AVVideoWidthKey : @(width),
        AVVideoHeightKey : @(height),
        AVVideoColorPropertiesKey : @{
            AVVideoColorPrimariesKey : AVVideoColorPrimaries_ITU_R_709_2,
            AVVideoTransferFunctionKey : AVVideoTransferFunction_ITU_R_709_2,
            AVVideoYCbCrMatrixKey : AVVideoYCbCrMatrix_ITU_R_709_2,
        },
        // Text needs bits: a desktop is all sharp edges.
        AVVideoCompressionPropertiesKey : @{
            AVVideoAverageBitRateKey : @16000000,
            AVVideoExpectedSourceFrameRateKey : @(fps),
            AVVideoMaxKeyFrameIntervalKey : @(fps * 2),
            AVVideoProfileLevelKey : AVVideoProfileLevelH264HighAutoLevel,
        },
    };
    _input = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo outputSettings:settings];
    _input.expectsMediaDataInRealTime = YES;
    NSDictionary *buffers = @{
        (id)kCVPixelBufferPixelFormatTypeKey : @(kCVPixelFormatType_32BGRA),
        (id)kCVPixelBufferWidthKey : @(width),
        (id)kCVPixelBufferHeightKey : @(height),
        (id)kCVPixelBufferMetalCompatibilityKey : @YES,
        (id)kCVPixelBufferIOSurfacePropertiesKey : @{},
    };
    _adaptor = [AVAssetWriterInputPixelBufferAdaptor assetWriterInputPixelBufferAdaptorWithAssetWriterInput:_input
                                                                                 sourcePixelBufferAttributes:buffers];
    if (!_writer || ![_writer canAddInput:_input] || CVMetalTextureCacheCreate(NULL, NULL, device, NULL, &_cache) != kCVReturnSuccess) {
        NSLog(@"recording: %@", error ?: @"H.264 movies cannot be written here");
        return nil;
    }
    [_writer addInput:_input];
    // The writer starts once it is known whether there will be sound: tracks cannot be added later.
    [self startSound];
    return self;
}

- (void)dealloc
{
    if (_cache) CFRelease(_cache);
}

// The sound the Mac plays comes from a screen capture stream that is asked for next to no picture.
- (void)startSound
{
    [SCShareableContent getShareableContentExcludingDesktopWindows:YES onScreenWindowsOnly:YES
                                                 completionHandler:^(SCShareableContent *content, NSError *error) {
        SCDisplay *display = content.displays.firstObject;
        if (!display) {
            NSLog(@"recording without sound: %@", error.localizedDescription ?: @"no display to capture");
            return dispatch_async(self->_queue, ^{ [self startWriter]; });
        }
        SCStreamConfiguration *config = [SCStreamConfiguration new];
        config.capturesAudio = YES;
        config.excludesCurrentProcessAudio = YES;
        config.sampleRate = 48000;
        config.channelCount = 2;
        config.width = 2;
        config.height = 2;
        config.minimumFrameInterval = CMTimeMake(1, 1);
        config.showsCursor = NO;
        SCStream *stream = [[SCStream alloc] initWithFilter:[[SCContentFilter alloc] initWithDisplay:display excludingWindows:@[]]
                                               configuration:config delegate:self];
        // Its few pictures are taken and dropped: left without a taker, the system complains about each one.
        [stream addStreamOutput:self type:SCStreamOutputTypeScreen sampleHandlerQueue:self->_queue error:nil];
        [stream addStreamOutput:self type:SCStreamOutputTypeAudio sampleHandlerQueue:self->_queue error:nil];
        [stream startCaptureWithCompletionHandler:^(NSError *failed) {
            dispatch_async(self->_queue, ^{
                if (failed) NSLog(@"recording without sound: %@", failed.localizedDescription);
                // Stopped before it began.
                else if (self->_finished) [stream stopCaptureWithCompletionHandler:nil];
                else self->_sound = stream;
                [self startWriter];
            });
        }];
    }];
}

- (void)startWriter
{
    if (_finished) return;
    if (_sound) {
        AudioChannelLayout stereo = {.mChannelLayoutTag = kAudioChannelLayoutTag_Stereo};
        NSDictionary *settings = @{
            AVFormatIDKey : @(kAudioFormatMPEG4AAC),
            AVSampleRateKey : @48000,
            AVNumberOfChannelsKey : @2,
            AVEncoderBitRateKey : @192000,
            AVChannelLayoutKey : [NSData dataWithBytes:&stereo length:sizeof(stereo)],
        };
        AVAssetWriterInput *audio = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeAudio outputSettings:settings];
        audio.expectsMediaDataInRealTime = YES;
        if ([_writer canAddInput:audio]) [_writer addInput:(_audio = audio)];
    }
    if (![_writer startWriting]) {
        _failed = YES;
        return NSLog(@"recording: %@", _writer.error);
    }
    _writing = true;
}

- (void)stream:(SCStream *)stream didOutputSampleBuffer:(CMSampleBufferRef)sample ofType:(SCStreamOutputType)type
{
    if (type != SCStreamOutputTypeAudio || !_started || _finished || _failed || !_audio.readyForMoreMediaData) return;
    // The movie begins with its first picture.
    if (!CMSampleBufferDataIsReady(sample) || CMTimeCompare(CMSampleBufferGetPresentationTimeStamp(sample), _start) < 0) return;
    [_audio appendSampleBuffer:sample];
    [self drain];
}

// The writer takes pictures and sound in turn: a picture it is not ready for waits, a few at most.
- (void)drain
{
    while (_waiting.count && _input.readyForMoreMediaData && !_failed) {
        DeskRecorderFrame *frame = _waiting.firstObject;
        [_waiting removeObjectAtIndex:0];
        if ([_adaptor appendPixelBuffer:frame.buffer withPresentationTime:frame.stamp]) continue;
        _failed = YES;
        NSLog(@"recording stopped: %@", _writer.error);
    }
}

- (void)stream:(SCStream *)stream didStopWithError:(NSError *)error
{
    NSLog(@"recording: the sound stopped (%@)", error.localizedDescription);
}

- (DeskRecorderFrame *)nextFrame
{
    // Not started yet, or the encoder is behind: skipping a frame beats queueing them up.
    if (!_writing.load() || _drawing.load() >= 3 || !_adaptor.pixelBufferPool) return nil;
    DeskRecorderFrame *frame = [DeskRecorderFrame new];
    CVPixelBufferRef buffer = NULL;
    CVMetalTextureRef wrapper = NULL;
    NSDictionary *usage = @{(id)kCVMetalTextureUsage : @(MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead)};
    if (CVPixelBufferPoolCreatePixelBuffer(NULL, _adaptor.pixelBufferPool, &buffer) != kCVReturnSuccess) return nil;
    frame.buffer = buffer;
    // Same format as the panel's drawable: the pipeline writes sRGB.
    if (CVMetalTextureCacheCreateTextureFromImage(NULL, _cache, buffer, (__bridge CFDictionaryRef)usage, MTLPixelFormatBGRA8Unorm_sRGB,
                                                  _width, _height, 0, &wrapper) != kCVReturnSuccess)
        return nil;
    frame.wrapper = wrapper;
    frame.texture = CVMetalTextureGetTexture(wrapper);
    if (!frame.texture) return nil;
    _drawing++;
    return frame;
}

- (void)append:(DeskRecorderFrame *)frame at:(double)time
{
    dispatch_async(_queue, ^{
        self->_drawing--;
        if (self->_finished || self->_failed) return;
        // Stamped on the host clock, the one the sound comes stamped with.
        frame.stamp = CMTimeMakeWithSeconds(time, 90000);
        if (!self->_started) [self->_writer startSessionAtSourceTime:(self->_start = frame.stamp)];
        self->_started = YES;
        [self->_waiting addObject:frame];
        if (self->_waiting.count > 4) [self->_waiting removeObjectAtIndex:0];
        [self drain];
    });
}

- (void)finish:(void (^)(BOOL saved))done
{
    dispatch_async(_queue, ^{
        self->_finished = YES;
        [self->_sound stopCaptureWithCompletionHandler:nil];
        self->_sound = nil;
        void (^report)(BOOL) = ^(BOOL saved) {
            if (!saved) NSLog(@"recording: %@", self->_writer.error.localizedDescription ?: @"nothing was recorded");
            if (done) dispatch_async(dispatch_get_main_queue(), ^{ done(saved); });
        };
        if (!self->_started || self->_failed) {
            if (self->_writer.status == AVAssetWriterStatusWriting) [self->_writer cancelWriting];
            return report(NO);
        }
        [self drain];
        [self->_input markAsFinished];
        [self->_audio markAsFinished];
        [self->_writer finishWritingWithCompletionHandler:^{ report(self->_writer.status == AVAssetWriterStatusCompleted); }];
    });
}

@end
