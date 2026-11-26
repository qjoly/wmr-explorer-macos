// recorder.mm — writes frames drawn by the renderer, the sound the Mac plays and the microphone to an
// H.264 movie.
#import "desk.h"

#import <AVFoundation/AVFoundation.h>
#import <CoreVideo/CoreVideo.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#include <atomic>
#include <vector>

// Sound is mixed at one rate, on a clock that starts with the movie.
static const int kRate = 48000;
static const int64_t kRing = kRate * 2; // how much of each source is kept before it is written
static const int64_t kLag = kRate / 4;  // a source further behind than that is not waited for
enum { SourceMac, SourceMicrophone, SourceCount };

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
    BOOL _microphone;
    // The mixer: each source as stereo samples at their place on the movie's clock.
    std::vector<float> _ring[SourceCount][2];
    int64_t _end[SourceCount]; // frame after the last one a source delivered
    BOOL _live[SourceCount];
    int64_t _mixed;            // frames written so far
    AVAudioConverter *_converter[SourceCount];
    AVAudioFormat *_plain;
    CMAudioFormatDescriptionRef _mixFormat;
    std::atomic<int> _drawing;
    std::atomic<bool> _writing;
    CMTime _start;           // of the first picture: the movie begins there
    BOOL _started, _finished, _failed;
    int _width, _height;
}

- (instancetype)initWithDevice:(id<MTLDevice>)device path:(NSString *)path width:(int)width height:(int)height fps:(int)fps
                    microphone:(BOOL)microphone
{
    self = [super init];
    _path = [path copy];
    _microphone = microphone;
    _plain = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:kRate channels:2];
    AudioStreamBasicDescription mix = {.mSampleRate = kRate, .mFormatID = kAudioFormatLinearPCM,
                                       .mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, .mBytesPerPacket = 8,
                                       .mFramesPerPacket = 1, .mBytesPerFrame = 8, .mChannelsPerFrame = 2, .mBitsPerChannel = 32};
    CMAudioFormatDescriptionCreate(NULL, &mix, 0, NULL, 0, NULL, NULL, &_mixFormat);
    for (int k = 0; k < SourceCount; k++)
        for (int c = 0; c < 2; c++) _ring[k][c].assign(kRing, 0);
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
    [self startSound:microphone];
    return self;
}

- (void)dealloc
{
    if (_cache) CFRelease(_cache);
    if (_mixFormat) CFRelease(_mixFormat);
}

// The sound the Mac plays, and the microphone, come from a screen capture stream that is asked for
// next to no picture.
- (void)startSound:(BOOL)microphone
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
        if (@available(macOS 15.0, *)) config.captureMicrophone = microphone;
        SCStream *stream = [[SCStream alloc] initWithFilter:[[SCContentFilter alloc] initWithDisplay:display excludingWindows:@[]]
                                               configuration:config delegate:self];
        // Its few pictures are taken and dropped: left without a taker, the system complains about each one.
        [stream addStreamOutput:self type:SCStreamOutputTypeScreen sampleHandlerQueue:self->_queue error:nil];
        [stream addStreamOutput:self type:SCStreamOutputTypeAudio sampleHandlerQueue:self->_queue error:nil];
        if (@available(macOS 15.0, *))
            if (microphone) [stream addStreamOutput:self type:SCStreamOutputTypeMicrophone sampleHandlerQueue:self->_queue error:nil];
        [stream startCaptureWithCompletionHandler:^(NSError *failed) {
            // Better the sound of the Mac alone than none.
            if (failed && microphone) {
                NSLog(@"recording without the microphone: %@", failed.localizedDescription);
                return [self startSound:NO];
            }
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
    if (type == SCStreamOutputTypeScreen || !_started || _finished || _failed) return;
    // The movie begins with its first picture.
    if (!CMSampleBufferDataIsReady(sample) || CMTimeCompare(CMSampleBufferGetPresentationTimeStamp(sample), _start) < 0) return;
    [self feed:sample source:type == SCStreamOutputTypeAudio ? SourceMac : SourceMicrophone];
    [self mix];
    [self drain];
}

// Puts what a source delivers at its place on the movie's clock, as stereo at the mixing rate.
- (void)feed:(CMSampleBufferRef)sample source:(int)k
{
    CMItemCount count = CMSampleBufferGetNumSamples(sample);
    CMAudioFormatDescriptionRef description = CMSampleBufferGetFormatDescription(sample);
    if (count <= 0 || !description) return;
    // More than two channels come with a layout, and need it.
    const AudioChannelLayout *layout = CMAudioFormatDescriptionGetChannelLayout(description, NULL);
    const AudioStreamBasicDescription *stream = CMAudioFormatDescriptionGetStreamBasicDescription(description);
    AVAudioFormat *format = !stream ? nil
                            : layout ? [[AVAudioFormat alloc] initWithStreamDescription:stream channelLayout:[[AVAudioChannelLayout alloc] initWithLayout:layout]]
                                     : [[AVAudioFormat alloc] initWithStreamDescription:stream];
    AVAudioPCMBuffer *given = format ? [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:(AVAudioFrameCount)count] : nil;
    if (!given) return;
    given.frameLength = (AVAudioFrameCount)count;
    if (CMSampleBufferCopyPCMDataIntoAudioBufferList(sample, 0, (int32_t)count, given.mutableAudioBufferList) != noErr) return;
    AVAudioPCMBuffer *plain = given;
    if (![format isEqual:_plain]) {
        // A microphone speaks its own format, often mono and at another rate.
        if (![_converter[k].inputFormat isEqual:format]) {
            _converter[k] = [[AVAudioConverter alloc] initFromFormat:format toFormat:_plain];
            // A single channel goes to both ears.
            if (format.channelCount == 1) _converter[k].channelMap = @[@0, @0];
        }
        plain = [[AVAudioPCMBuffer alloc] initWithPCMFormat:_plain frameCapacity:(AVAudioFrameCount)(count * kRate / format.sampleRate) + 64];
        __block BOOL handed = NO;
        AVAudioConverterOutputStatus status = [_converter[k] convertToBuffer:plain error:nil
                                                       withInputFromBlock:^AVAudioBuffer *(AVAudioPacketCount wanted, AVAudioConverterInputStatus *state) {
            *state = handed ? AVAudioConverterInputStatus_NoDataNow : AVAudioConverterInputStatus_HaveData;
            if (handed) return nil;
            handed = YES;
            return given;
        }];
        if (!_converter[k] || status == AVAudioConverterOutputStatus_Error) return;
    }
    int64_t n = plain.frameLength, at = llround(CMTimeGetSeconds(CMTimeSubtract(CMSampleBufferGetPresentationTimeStamp(sample), _start)) * kRate);
    // The buffers of a running source follow one another: rounding must leave no hole nor overlap.
    if (_live[k] && llabs(at - _end[k]) <= kRate / 500) at = _end[k];
    _live[k] = YES;
    // A real gap is silence.
    for (int64_t f = MAX(_end[k], at - kRing); f < at; f++) _ring[k][0][f % kRing] = _ring[k][1][f % kRing] = 0;
    for (int64_t i = 0; i < n; i++) {
        // Written already: it came too late.
        if (at + i < _mixed) continue;
        _ring[k][0][(at + i) % kRing] = plain.floatChannelData[0][i];
        _ring[k][1][(at + i) % kRing] = plain.floatChannelData[1][i];
    }
    _end[k] = MAX(_end[k], at + n);
}

// Writes what the sources have delivered so far, added up. One that lags or went quiet counts as silent.
- (void)mix
{
    int64_t latest = 0, upTo = INT64_MAX;
    for (int k = 0; k < SourceCount; k++)
        if (_live[k]) latest = MAX(latest, _end[k]);
    for (int k = 0; k < SourceCount; k++)
        if (_live[k]) upTo = MIN(upTo, MAX(_end[k], latest - kLag));
    if (!_audio || upTo == INT64_MAX) return;
    // The writer kept us waiting longer than the sources are kept: that stretch is lost.
    if (latest - _mixed > kRing - kLag) _mixed = latest - kLag;
    while (upTo - _mixed >= 1024 && _audio.readyForMoreMediaData && !_failed) {
        int64_t n = MIN(upTo - _mixed, (int64_t)4800);
        size_t bytes = (size_t)n * 2 * sizeof(float);
        CMBlockBufferRef block = NULL;
        CMSampleBufferRef mixed = NULL;
        if (CMBlockBufferCreateWithMemoryBlock(NULL, NULL, bytes, NULL, NULL, 0, bytes, kCMBlockBufferAssureMemoryNowFlag, &block) != noErr) return;
        char *memory = NULL;
        CMBlockBufferGetDataPointer(block, 0, NULL, NULL, &memory);
        float *out = (float *)memory;
        for (int64_t i = 0; i < n; i++) {
            int64_t f = _mixed + i;
            float left = 0, right = 0;
            for (int k = 0; k < SourceCount; k++) {
                if (!_live[k] || f >= _end[k]) continue;
                left += _ring[k][0][f % kRing];
                right += _ring[k][1][f % kRing];
            }
            out[2 * i] = fmaxf(-1, fminf(1, left));
            out[2 * i + 1] = fmaxf(-1, fminf(1, right));
        }
        CMTime stamp = CMTimeAdd(_start, CMTimeMake(_mixed, kRate));
        if (CMAudioSampleBufferCreateReadyWithPacketDescriptions(NULL, block, _mixFormat, n, stamp, NULL, &mixed) == noErr) {
            [_audio appendSampleBuffer:mixed];
            CFRelease(mixed);
        }
        CFRelease(block);
        _mixed += n;
    }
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
