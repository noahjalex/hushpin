#import "mac-audio-capture.h"

#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreAudio/CoreAudio.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#import <IOKit/IOMessage.h>
#import <IOKit/pwr_mgt/IOPMLib.h>

#include <fcntl.h>
#include <stdatomic.h>
#include <stdio.h>
#include <time.h>
#include <unistd.h>
#include <stdlib.h>
#include <string.h>

static OSStatus HushpinDefaultInputListener(AudioObjectID object, UInt32 count, const AudioObjectPropertyAddress addresses[], void *context);

static void set_error(char *buffer, size_t length, NSString *message) {
    if (buffer == NULL || length == 0) return;
    snprintf(buffer, length, "%s", message.UTF8String ?: "unknown capture error");
}

static const double kLiveSampleRate = 16000;
static const int kWavHeaderBytes = 44;

static void put16(uint8_t *at, uint16_t value) { value = OSSwapHostToLittleInt16(value); memcpy(at, &value, 2); }
static void put32(uint8_t *at, uint32_t value) { value = OSSwapHostToLittleInt32(value); memcpy(at, &value, 4); }

// 16 kHz mono IEEE-float WAV header.
static void live_wav_header(uint8_t header[kWavHeaderBytes], uint32_t data_bytes) {
    memcpy(header, "RIFF", 4); put32(header + 4, 36 + data_bytes); memcpy(header + 8, "WAVEfmt ", 8);
    put32(header + 16, 16); put16(header + 20, 3); put16(header + 22, 1); put32(header + 24, (uint32_t)kLiveSampleRate);
    put32(header + 28, (uint32_t)kLiveSampleRate * 4); put16(header + 32, 4); put16(header + 34, 32);
    memcpy(header + 36, "data", 4); put32(header + 40, data_bytes);
}

static uint64_t now_ns(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }

static void copy_string(char *buffer, size_t length, NSString *value) {
    if (buffer != NULL && length > 0) snprintf(buffer, length, "%s", value.UTF8String ?: "");
}

// Shutdown deadlines. ScreenCaptureKit and the writer queue normally finish in well under a second.
static const int64_t kStreamStopTimeoutNs = 15 * NSEC_PER_SEC;
static const int64_t kWriterQueueTimeoutNs = 15 * NSEC_PER_SEC;
static const int64_t kWriterFinishTimeoutNs = 30 * NSEC_PER_SEC;
static const double kArchiveSampleRate = 48000;

// Converts any capture buffer to mono float at one sample rate, rebuilding the converter after device format changes.
@interface HushpinConverter : NSObject
@property(nonatomic) AVAudioFormat *outputFormat;
@property(nonatomic) AVAudioConverter *converter;
@property(nonatomic) BOOL formatChanged;
@end

@implementation HushpinConverter
- (instancetype)initWithSampleRate:(double)sampleRate {
    self = [super init];
    _outputFormat = [[AVAudioFormat alloc] initWithCommonFormat:AVAudioPCMFormatFloat32 sampleRate:sampleRate channels:1 interleaved:NO];
    return self;
}

// Returns nil and names the failed step, or a buffer that may have zero frames while the resampler fills.
- (AVAudioPCMBuffer *)convert:(CMSampleBufferRef)sample step:(NSString **)step {
    AVAudioFormat *inputFormat = [[AVAudioFormat alloc] initWithCMAudioFormatDescription:CMSampleBufferGetFormatDescription(sample)];
    _formatChanged = NO;
    if (_converter == nil || ![_converter.inputFormat isEqual:inputFormat]) {
        _converter = [[AVAudioConverter alloc] initFromFormat:inputFormat toFormat:_outputFormat];
        _converter.downmix = YES;
        _formatChanged = YES;
    }
    if (_converter == nil) { *step = @"converter"; return nil; }

    AVAudioFrameCount frames = (AVAudioFrameCount)CMSampleBufferGetNumSamples(sample);
    AVAudioPCMBuffer *input = [[AVAudioPCMBuffer alloc] initWithPCMFormat:inputFormat frameCapacity:frames];
    if (input == nil) { *step = @"buffer"; return nil; }
    input.frameLength = frames; // sizes mutableAudioBufferList for the copy
    if (CMSampleBufferCopyPCMDataIntoAudioBufferList(sample, 0, frames, input.mutableAudioBufferList) != noErr) { *step = @"copy"; return nil; }

    AVAudioFrameCount capacity = (AVAudioFrameCount)(frames * _outputFormat.sampleRate / inputFormat.sampleRate) + 256;
    AVAudioPCMBuffer *output = [[AVAudioPCMBuffer alloc] initWithPCMFormat:_outputFormat frameCapacity:capacity];
    __block BOOL supplied = NO;
    NSError *error = nil;
    AVAudioConverterOutputStatus status = [_converter convertToBuffer:output error:&error withInputFromBlock:^AVAudioBuffer *(AVAudioPacketCount count, AVAudioConverterInputStatus *inputStatus) {
        if (supplied) { *inputStatus = AVAudioConverterInputStatus_NoDataNow; return nil; }
        supplied = YES; *inputStatus = AVAudioConverterInputStatus_HaveData; return input;
    }];
    if (status == AVAudioConverterOutputStatus_Error) { *step = error.localizedDescription ?: @"convert"; return nil; }
    return output;
}
@end

// One track's open live chunk file.
@interface HushpinLiveTrack : NSObject
@property(nonatomic, copy) NSString *name;
@property(nonatomic) HushpinConverter *converter;
@property(nonatomic) int fd;
@property(nonatomic) int64_t chunk;
@end

@implementation HushpinLiveTrack
- (instancetype)initWithName:(NSString *)name {
    self = [super init];
    _name = name; _converter = [[HushpinConverter alloc] initWithSampleRate:kLiveSampleRate]; _fd = -1; _chunk = -1;
    return self;
}

- (void)closeChunk { if (_fd >= 0) close(_fd); _fd = -1; _chunk = -1; }
@end

@interface HushpinCaptureSession : NSObject <SCStreamOutput, SCStreamDelegate> {
    atomic_llong _liveChunksReady;
    atomic_int _liveFailed;
    atomic_ullong _lastMicrophoneSampleNs;
    atomic_int _closing;     // stop began finalizing; callbacks drop later samples
    atomic_int _streamEnded; // ScreenCaptureKit reported that the stream stopped
}
@property(nonatomic) SCStream *stream;
@property(nonatomic) SCStreamConfiguration *configuration;
@property(nonatomic) AVAssetWriter *systemWriter;
@property(nonatomic) AVAssetWriter *microphoneWriter;
@property(nonatomic) AVAssetWriterInput *systemInput;
@property(nonatomic) AVAssetWriterInput *microphoneInput;
@property(nonatomic) dispatch_queue_t writerQueue;
// System samples held until the writers start; the microphone may never deliver.
@property(nonatomic) NSMutableArray *pendingSystem;
@property(nonatomic) CMSampleBufferRef pendingMicrophone;
// Archive microphone position (origin plus frames written). CAF cannot hold gaps, so missing audio is written as silence.
@property(nonatomic) CMTime microphoneEnd;
@property(nonatomic) BOOL finalized;
@property(nonatomic) BOOL stopped;
@property(nonatomic, copy) NSString *stopError;
@property(nonatomic) NSFileHandle *logFile;
@property(nonatomic) atomic_int state;
// First capture failure; later errors never replace it. Guarded by @synchronized(self).
@property(nonatomic, copy) NSString *failure;
// User-visible microphone status. Guarded by @synchronized(self).
@property(nonatomic, copy) NSString *microphoneDevice;
@property(nonatomic, copy) NSString *microphoneProblem;
@property(nonatomic) BOOL writersStarted;
@property(nonatomic) HushpinConverter *microphoneConverter;
@property(nonatomic) BOOL microphoneConversionFailing;
@property(nonatomic) CMTime origin;
@property(nonatomic, copy) NSString *liveDirectory;
@property(nonatomic) int64_t liveChunkFrames;
@property(nonatomic) int64_t liveEndFrame;
@property(nonatomic) HushpinLiveTrack *liveSystem;
@property(nonatomic) HushpinLiveTrack *liveMicrophone;
- (void)appendSample:(CMSampleBufferRef)sample type:(SCStreamOutputType)type;
- (void)markFailure:(NSString *)message;
@end

@implementation HushpinCaptureSession

- (instancetype)initWithSystemPath:(NSString *)systemPath microphonePath:(NSString *)microphonePath logPath:(NSString *)logPath liveDirectory:(NSString *)liveDirectory liveChunkSeconds:(double)liveChunkSeconds error:(NSString **)error {
    self = [super init];
    if (self == nil) return nil;

    _microphoneConverter = [[HushpinConverter alloc] initWithSampleRate:48000];
    if (liveDirectory != nil) {
        _liveDirectory = liveDirectory;
        _liveChunkFrames = (int64_t)llround(liveChunkSeconds * kLiveSampleRate);
        if (_liveChunkFrames <= 0) { *error = @"live chunk duration must be positive"; return nil; }
        _liveSystem = [[HushpinLiveTrack alloc] initWithName:@"system"];
        _liveMicrophone = [[HushpinLiveTrack alloc] initWithName:@"microphone"];
    }

    atomic_init(&_liveChunksReady, 0);
    atomic_init(&_liveFailed, 0);
    atomic_init(&_lastMicrophoneSampleNs, 0);
    atomic_init(&_closing, 0);
    atomic_init(&_streamEnded, 0);
    _pendingSystem = [NSMutableArray array];
    _writerQueue = dispatch_queue_create("com.hushpin.capture.writer", DISPATCH_QUEUE_SERIAL);
    atomic_init(&_state, HUSHPIN_CAPTURE_RECORDING);

    [[NSFileManager defaultManager] createFileAtPath:logPath contents:nil attributes:@{ NSFilePosixPermissions: @0600 }];
    _logFile = [NSFileHandle fileHandleForWritingAtPath:logPath];

    NSDictionary *systemSettings = @{ AVFormatIDKey: @(kAudioFormatLinearPCM), AVSampleRateKey: @48000, AVNumberOfChannelsKey: @2, AVLinearPCMBitDepthKey: @16, AVLinearPCMIsFloatKey: @NO, AVLinearPCMIsBigEndianKey: @NO, AVLinearPCMIsNonInterleaved: @NO };
    NSDictionary *microphoneSettings = @{ AVFormatIDKey: @(kAudioFormatLinearPCM), AVSampleRateKey: @48000, AVNumberOfChannelsKey: @1, AVLinearPCMBitDepthKey: @16, AVLinearPCMIsFloatKey: @NO, AVLinearPCMIsBigEndianKey: @NO, AVLinearPCMIsNonInterleaved: @NO };
    NSError *writerError = nil;
    _systemWriter = [[AVAssetWriter alloc] initWithURL:[NSURL fileURLWithPath:systemPath] fileType:AVFileTypeCoreAudioFormat error:&writerError];
    if (_systemWriter == nil) { *error = writerError.localizedDescription; return nil; }
    _microphoneWriter = [[AVAssetWriter alloc] initWithURL:[NSURL fileURLWithPath:microphonePath] fileType:AVFileTypeCoreAudioFormat error:&writerError];
    if (_microphoneWriter == nil) { *error = writerError.localizedDescription; return nil; }

    _systemInput = [[AVAssetWriterInput alloc] initWithMediaType:AVMediaTypeAudio outputSettings:systemSettings];
    _microphoneInput = [[AVAssetWriterInput alloc] initWithMediaType:AVMediaTypeAudio outputSettings:microphoneSettings];
    _systemInput.expectsMediaDataInRealTime = YES;
    _microphoneInput.expectsMediaDataInRealTime = YES;
    if (![_systemWriter canAddInput:_systemInput] || ![_microphoneWriter canAddInput:_microphoneInput]) {
        *error = @"cannot configure CAF audio writers";
        return nil;
    }

    [_systemWriter addInput:_systemInput];
    [_microphoneWriter addInput:_microphoneInput];
    if (![_systemWriter startWriting] || ![_microphoneWriter startWriting]) {
        *error = _systemWriter.error.localizedDescription ?: _microphoneWriter.error.localizedDescription ?: @"cannot start CAF writers";
        return nil;
    }
    return self;
}

- (void)log:(NSString *)line {
    @synchronized (self) {
        NSData *data = [[NSString stringWithFormat:@"%@ %@\n", [NSDate date], line] dataUsingEncoding:NSUTF8StringEncoding];
        [_logFile writeData:data error:nil];
    }
}

// Keeps the first failure. The message is stored before the state so a reader that sees FAILED can read it.
- (void)markFailure:(NSString *)message {
    @synchronized (self) {
        if (_failure != nil) return;
        _failure = message ?: @"capture failed";
    }
    atomic_store(&_state, HUSHPIN_CAPTURE_FAILED);
    [self log:[NSString stringWithFormat:@"capture failure: %@", message]];
}

- (void)setMicrophoneDevice:(NSString *)device problem:(NSString *)problem {
    @synchronized (self) {
        if (device != nil) _microphoneDevice = device;
        _microphoneProblem = problem;
    }
    [self log:problem ?: [NSString stringWithFormat:@"microphone switched to %@", device]];
}

// Starts both archive writers once system and microphone audio arrived, after one second of system audio alone
// (a missing microphone must not block system audio), or when forced at stop.
- (void)startWritersIfReady:(BOOL)force {
    if (_writersStarted) return;
    CMTime system = _pendingSystem.count ? CMSampleBufferGetPresentationTimeStamp((__bridge CMSampleBufferRef)_pendingSystem.firstObject) : kCMTimeInvalid;
    CMTime microphone = _pendingMicrophone ? CMSampleBufferGetPresentationTimeStamp(_pendingMicrophone) : kCMTimeInvalid;
    if (!CMTIME_IS_VALID(system) && !CMTIME_IS_VALID(microphone)) return;
    if (!force) {
        if (!CMTIME_IS_VALID(system)) return;
        if (!CMTIME_IS_VALID(microphone)) {
            CMTime last = CMSampleBufferGetPresentationTimeStamp((__bridge CMSampleBufferRef)_pendingSystem.lastObject);
            if (CMTimeGetSeconds(CMTimeSubtract(last, system)) < 1) return;
            [self log:@"no microphone audio yet; recording system audio and writing microphone silence until it arrives"];
        }
    }

    CMTime origin = !CMTIME_IS_VALID(microphone) || (CMTIME_IS_VALID(system) && CMTimeCompare(system, microphone) <= 0) ? system : microphone;
    [_systemWriter startSessionAtSourceTime:origin];
    [_microphoneWriter startSessionAtSourceTime:origin];
    _origin = origin;
    _microphoneEnd = origin;
    _writersStarted = YES;

    if (_pendingMicrophone) {
        [self appendMicrophone:_pendingMicrophone];
        [self appendLive:_pendingMicrophone track:_liveMicrophone];
        CFRelease(_pendingMicrophone); _pendingMicrophone = NULL;
    }
    for (id sample in _pendingSystem) [self appendSystem:(__bridge CMSampleBufferRef)sample];
    [_pendingSystem removeAllObjects];
}

// Returns YES when the sample was written. A writer that is not ready drops the sample (real-time input).
- (BOOL)append:(CMSampleBufferRef)sample input:(AVAssetWriterInput *)input writer:(AVAssetWriter *)writer {
    NSString *track = writer == _systemWriter ? @"system" : @"microphone";
    if (writer.status != AVAssetWriterStatusWriting) {
        [self markFailure:[NSString stringWithFormat:@"%@ audio writer failed: %@", track, writer.error.localizedDescription ?: @"unknown error"]];
        return NO;
    }
    if (!input.readyForMoreMediaData) return NO;
    if ([input appendSampleBuffer:sample]) return YES;
    [self markFailure:[NSString stringWithFormat:@"%@ audio writer failed: %@", track, writer.error.localizedDescription ?: @"append failed"]];
    return NO;
}

- (void)appendSystem:(CMSampleBufferRef)sample {
    [self append:sample input:_systemInput writer:_systemWriter];
    [self appendLive:sample track:_liveSystem];
    // While the microphone is missing, keep its track on the system timeline, one second behind to allow for late samples.
    [self padMicrophoneUntil:CMTimeSubtract(CMSampleBufferGetPresentationTimeStamp(sample), CMTimeMake(1, 1))];
}

// Appends a normalized (48 kHz mono float) microphone sample at its timeline position.
- (void)appendMicrophone:(CMSampleBufferRef)sample {
    CMTime start = CMSampleBufferGetPresentationTimeStamp(sample);
    CMTime duration = CMTimeMake(CMSampleBufferGetNumSamples(sample), (int32_t)kArchiveSampleRate);
    if (CMTimeGetSeconds(CMTimeSubtract(CMTimeAdd(start, duration), _microphoneEnd)) < -0.02) return; // already covered by silence
    [self padMicrophoneUntil:start];
    if ([self append:sample input:_microphoneInput writer:_microphoneWriter]) _microphoneEnd = CMTimeAdd(_microphoneEnd, duration);
}

- (void)padMicrophoneUntil:(CMTime)time {
    if (!_writersStarted) return;
    double gap;
    while ((gap = CMTimeGetSeconds(CMTimeSubtract(time, _microphoneEnd))) > 0.02) {
        AVAudioFrameCount frames = (AVAudioFrameCount)llround(MIN(gap, 0.5) * kArchiveSampleRate);
        AVAudioPCMBuffer *silence = [[AVAudioPCMBuffer alloc] initWithPCMFormat:_microphoneConverter.outputFormat frameCapacity:frames];
        if (silence == nil) return;
        silence.frameLength = frames;
        memset(silence.floatChannelData[0], 0, frames * sizeof(float));
        CMSampleBufferRef sample = [self copySampleFromBuffer:silence at:_microphoneEnd];
        if (sample == NULL) return;
        BOOL appended = [self append:sample input:_microphoneInput writer:_microphoneWriter];
        CFRelease(sample);
        if (!appended) return; // writer busy: continue with the next sample
        _microphoneEnd = CMTimeAdd(_microphoneEnd, CMTimeMake(frames, (int32_t)kArchiveSampleRate));
    }
}

// Returns a +1 sample buffer in the normalized microphone format, or NULL.
- (CMSampleBufferRef)copySampleFromBuffer:(AVAudioPCMBuffer *)buffer at:(CMTime)time {
    CMSampleBufferRef sample = NULL;
    if (CMAudioSampleBufferCreateWithPacketDescriptions(kCFAllocatorDefault, NULL, false, NULL, NULL, buffer.format.formatDescription, buffer.frameLength, time, NULL, &sample) != noErr) return NULL;
    if (CMSampleBufferSetDataBufferFromAudioBufferList(sample, kCFAllocatorDefault, kCFAllocatorDefault, 0, buffer.audioBufferList) != noErr) { CFRelease(sample); return NULL; }
    return sample;
}

// Microphones differ in sample rate and channels (AirPods 24 kHz, built-in 48 kHz). The writer locks onto the first
// format it sees, so convert every microphone buffer to 48 kHz mono float before it reaches the writer.
// Returns a +1 sample buffer, or NULL when conversion fails or yields no frames yet.
- (CMSampleBufferRef)copyNormalizedMicrophoneSample:(CMSampleBufferRef)sample {
    NSString *step = nil;
    AVAudioPCMBuffer *output = [_microphoneConverter convert:sample step:&step];
    if (_microphoneConverter.formatChanged) {
        AVAudioFormat *inputFormat = _microphoneConverter.converter.inputFormat;
        [self log:[NSString stringWithFormat:@"microphone format %.0f Hz, %u channel(s)", inputFormat.sampleRate, inputFormat.channelCount]];
    }
    if (output == nil) return [self microphoneConversionFailed:step];
    if (output.frameLength == 0) return NULL;

    CMSampleBufferRef normalized = [self copySampleFromBuffer:output at:CMSampleBufferGetPresentationTimeStamp(sample)];
    if (normalized == NULL) return [self microphoneConversionFailed:@"create"];

    _microphoneConversionFailing = NO;
    return normalized;
}

- (NSString *)liveChunkPath:(int64_t)chunk track:(HushpinLiveTrack *)track partial:(BOOL)partial {
    NSString *name = [NSString stringWithFormat:@"chunk-%06lld-%@.wav%@", chunk + 1, track.name, partial ? @".partial" : @""];
    return [_liveDirectory stringByAppendingPathComponent:name];
}

- (void)failLive:(NSString *)step {
    if (atomic_exchange(&_liveFailed, 1) == 0) [self log:[NSString stringWithFormat:@"live chunk %@ failed: %s; archive capture continues", step, strerror(errno)]];
    [_liveSystem closeChunk]; [_liveMicrophone closeChunk];
}

// Writes the header, pads missing audio with silence, and renames both tracks' files so chunk is complete on disk.
- (BOOL)publishLiveChunk:(int64_t)chunk frames:(int64_t)frames {
    for (HushpinLiveTrack *track in @[_liveSystem, _liveMicrophone]) {
        if (track.chunk == chunk) [track closeChunk];

        NSString *partial = [self liveChunkPath:chunk track:track partial:YES];
        int fd = open(partial.fileSystemRepresentation, O_RDWR | O_CREAT, 0600);
        if (fd < 0) { [self failLive:@"open"]; return NO; }

        uint8_t header[kWavHeaderBytes];
        live_wav_header(header, (uint32_t)(frames * 4));
        BOOL okay = ftruncate(fd, kWavHeaderBytes + frames * 4) == 0 && pwrite(fd, header, kWavHeaderBytes, 0) == kWavHeaderBytes;
        okay = close(fd) == 0 && okay;
        if (!okay || rename(partial.fileSystemRepresentation, [self liveChunkPath:chunk track:track partial:NO].fileSystemRepresentation) != 0) { [self failLive:@"publish"]; return NO; }
    }

    atomic_store(&_liveChunksReady, chunk + 1);
    return YES;
}

// Runs on the writer queue. Places frames by presentation time, so gaps become silence and both tracks share the timeline.
- (void)appendLive:(CMSampleBufferRef)sample track:(HushpinLiveTrack *)track {
    if (_liveDirectory == nil || atomic_load(&_liveFailed)) return;

    NSString *step = nil;
    AVAudioPCMBuffer *buffer = [track.converter convert:sample step:&step];
    if (buffer == nil) { [self log:[NSString stringWithFormat:@"dropping live %@ audio: %@ failed", track.name, step]]; return; }
    int64_t count = buffer.frameLength;
    if (count == 0) return;

    const float *data = buffer.floatChannelData[0];
    int64_t position = llround(CMTimeGetSeconds(CMTimeSubtract(CMSampleBufferGetPresentationTimeStamp(sample), _origin)) * kLiveSampleRate);
    if (position < 0) { data -= position; count += position; position = 0; }

    int64_t published = atomic_load(&_liveChunksReady);
    while (count > 0) {
        int64_t chunk = position / _liveChunkFrames;
        int64_t offset = position - chunk * _liveChunkFrames;
        int64_t frames = MIN(count, _liveChunkFrames - offset);
        if (chunk >= published) { // frames for already published chunks arrived too late; the archive still has them
            if (track.chunk != chunk) {
                [track closeChunk];
                track.fd = open([self liveChunkPath:chunk track:track partial:YES].fileSystemRepresentation, O_RDWR | O_CREAT, 0600);
                if (track.fd < 0) { [self failLive:@"open"]; return; }
                track.chunk = chunk;
            }
            if (pwrite(track.fd, data, (size_t)frames * 4, kWavHeaderBytes + offset * 4) != frames * 4) { [self failLive:@"write"]; return; }
            _liveEndFrame = MAX(_liveEndFrame, position + frames);
        }
        data += frames; count -= frames; position += frames;
    }

    // ponytail: fixed half-second grace for the lagging track; late frames only miss live text.
    int64_t grace = (int64_t)(kLiveSampleRate / 2);
    while ((published + 1) * _liveChunkFrames + grace <= _liveEndFrame) {
        if (![self publishLiveChunk:published frames:_liveChunkFrames]) return;
        published++;
    }
}

- (void)finishLive {
    if (_liveDirectory == nil) return;
    int64_t published = atomic_load(&_liveChunksReady);
    while (!atomic_load(&_liveFailed) && published * _liveChunkFrames < _liveEndFrame) {
        if (![self publishLiveChunk:published frames:MIN(_liveChunkFrames, _liveEndFrame - published * _liveChunkFrames)]) break;
        published++;
    }

    [_liveSystem closeChunk]; [_liveMicrophone closeChunk];
}

- (CMSampleBufferRef)microphoneConversionFailed:(NSString *)step {
    if (!_microphoneConversionFailing) [self log:[NSString stringWithFormat:@"dropping microphone audio: %@ failed", step]];
    _microphoneConversionFailing = YES;
    return NULL;
}

// Runs on the writer queue. Samples queued before a stream failure are still retained.
- (void)appendSample:(CMSampleBufferRef)sample type:(SCStreamOutputType)type {
    if (_finalized) return;

    if (type == SCStreamOutputTypeAudio) {
        if (_writersStarted) [self appendSystem:sample];
        else { [_pendingSystem addObject:(__bridge id)sample]; [self startWritersIfReady:NO]; }
    } else if (type == SCStreamOutputTypeMicrophone) {
        atomic_store(&_lastMicrophoneSampleNs, now_ns());
        if (_writersStarted) [self appendLive:sample track:_liveMicrophone];

        CMSampleBufferRef normalized = [self copyNormalizedMicrophoneSample:sample];
        if (normalized == NULL) return;
        if (_writersStarted) [self appendMicrophone:normalized];
        else if (_pendingMicrophone == NULL) { _pendingMicrophone = (CMSampleBufferRef)CFRetain(normalized); [self startWritersIfReady:NO]; }
        CFRelease(normalized);
    }
}

- (void)stream:(SCStream *)stream didOutputSampleBuffer:(CMSampleBufferRef)sampleBuffer ofType:(SCStreamOutputType)type {
    if (!CMSampleBufferDataIsReady(sampleBuffer) || atomic_load(&_closing)) return;
    CFRetain(sampleBuffer);
    dispatch_async(_writerQueue, ^{
        [self appendSample:sampleBuffer type:type];
        CFRelease(sampleBuffer);
    });
}

- (void)stream:(SCStream *)stream didStopWithError:(NSError *)error {
    atomic_store(&_streamEnded, 1);
    NSString *message = error.localizedDescription ?: @"ScreenCaptureKit stopped capture";
    if (atomic_load(&_closing)) [self log:[NSString stringWithFormat:@"stream stopped during shutdown: %@", message]];
    else [self markFailure:message];
}

static NSString *default_input_property(AudioObjectPropertySelector selector) {
    AudioDeviceID device = kAudioObjectUnknown;
    UInt32 size = sizeof(device);
    AudioObjectPropertyAddress address = { kAudioHardwarePropertyDefaultInputDevice, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &address, 0, NULL, &size, &device) != noErr || device == kAudioObjectUnknown) return nil;

    CFStringRef value = NULL;
    size = sizeof(value);
    address.mSelector = selector;
    if (AudioObjectGetPropertyData(device, &address, 0, NULL, &size, &value) != noErr || value == NULL) return nil;
    return (__bridge_transfer NSString *)value;
}

// ScreenCaptureKit resolves "system default microphone" once at start, so pin the current default and re-pin on change.
- (void)defaultInputDidChange {
    NSString *uid = default_input_property(kAudioDevicePropertyDeviceUID);
    NSString *name = default_input_property(kAudioObjectPropertyName) ?: @"unknown";
    if (uid == nil || _stream == nil) { [self setMicrophoneDevice:nil problem:@"default microphone changed, but the new device is unavailable"]; return; }

    _configuration.microphoneCaptureDeviceID = uid;
    [_stream updateConfiguration:_configuration completionHandler:^(NSError *error) {
        if (error) [self setMicrophoneDevice:nil problem:[NSString stringWithFormat:@"cannot switch microphone to %@: %@", name, error.localizedDescription]];
        else [self setMicrophoneDevice:name problem:nil];
    }];
}

- (BOOL)start:(NSString **)error {
    dispatch_semaphore_t contentReady = dispatch_semaphore_create(0);
    __block SCShareableContent *content = nil;
    __block NSError *contentError = nil;
    [SCShareableContent getShareableContentWithCompletionHandler:^(SCShareableContent *value, NSError *valueError) {
        content = value; contentError = valueError; dispatch_semaphore_signal(contentReady);
    }];
    if (dispatch_semaphore_wait(contentReady, dispatch_time(DISPATCH_TIME_NOW, 15 * NSEC_PER_SEC)) != 0 || content == nil || content.displays.count == 0) {
        *error = contentError.localizedDescription ?: @"screen capture permission or a display is unavailable";
        return NO;
    }

    SCStreamConfiguration *configuration = [SCStreamConfiguration new];
    configuration.capturesAudio = YES;
    configuration.captureMicrophone = YES;
    configuration.sampleRate = 48000;
    configuration.channelCount = 2;
    configuration.queueDepth = 5;
    configuration.showsCursor = NO;
    configuration.microphoneCaptureDeviceID = default_input_property(kAudioDevicePropertyDeviceUID);
    _configuration = configuration;

    SCContentFilter *filter = [[SCContentFilter alloc] initWithDisplay:content.displays.firstObject excludingWindows:@[]];
    _stream = [[SCStream alloc] initWithFilter:filter configuration:configuration delegate:self];
    NSError *outputError = nil;
    if (![_stream addStreamOutput:self type:SCStreamOutputTypeAudio sampleHandlerQueue:dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0) error:&outputError] ||
        ![_stream addStreamOutput:self type:SCStreamOutputTypeMicrophone sampleHandlerQueue:dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0) error:&outputError]) {
        *error = outputError.localizedDescription ?: @"cannot add audio capture outputs";
        return NO;
    }

    dispatch_semaphore_t started = dispatch_semaphore_create(0);
    __block NSError *startError = nil;
    [_stream startCaptureWithCompletionHandler:^(NSError *valueError) { startError = valueError; dispatch_semaphore_signal(started); }];
    if (dispatch_semaphore_wait(started, dispatch_time(DISPATCH_TIME_NOW, 15 * NSEC_PER_SEC)) != 0 || startError != nil) {
        *error = startError.localizedDescription ?: @"ScreenCaptureKit did not start capture";
        return NO;
    }

    AudioObjectPropertyAddress address = { kAudioHardwarePropertyDefaultInputDevice, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    AudioObjectAddPropertyListener(kAudioObjectSystemObject, &address, HushpinDefaultInputListener, (__bridge void *)self);
    NSString *device = default_input_property(kAudioObjectPropertyName) ?: @"system default";
    @synchronized (self) { _microphoneDevice = device; }
    [self log:[NSString stringWithFormat:@"capture started (system audio and microphone %@)", device]];
    return YES;
}

// Idempotent. Stops the stream unless it already ended, then always tries to close the files. Returns NO with
// cleanup problems only; the first capture failure stays in `failure`. Native objects stay retained by queued
// blocks, so a timeout never frees memory still in use.
- (BOOL)stop:(NSString **)error {
    if (_stopped) { *error = _stopError; return _stopError == nil; }
    _stopped = YES;

    AudioObjectPropertyAddress address = { kAudioHardwarePropertyDefaultInputDevice, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    AudioObjectRemovePropertyListener(kAudioObjectSystemObject, &address, HushpinDefaultInputListener, (__bridge void *)self);

    NSMutableArray<NSString *> *problems = [NSMutableArray array];
    if (atomic_load(&_streamEnded) || _stream == nil) {
        [self log:@"stream already ended; skipping stop"];
    } else {
        dispatch_semaphore_t stopped = dispatch_semaphore_create(0);
        __block NSError *stopError = nil;
        [_stream stopCaptureWithCompletionHandler:^(NSError *valueError) { stopError = valueError; dispatch_semaphore_signal(stopped); }];
        if (dispatch_semaphore_wait(stopped, dispatch_time(DISPATCH_TIME_NOW, kStreamStopTimeoutNs)) != 0) [problems addObject:@"ScreenCaptureKit did not confirm stop within 15 s"];
        else if (stopError != nil && atomic_load(&_streamEnded)) [self log:[NSString stringWithFormat:@"stop after stream ended: %@", stopError.localizedDescription]];
        else if (stopError != nil) [problems addObject:[NSString stringWithFormat:@"ScreenCaptureKit stop failed: %@", stopError.localizedDescription]];
    }
    atomic_store(&_closing, 1);

    // Finalize on the writer queue, after already-queued samples and never concurrently with them.
    dispatch_semaphore_t queueDrained = dispatch_semaphore_create(0);
    dispatch_group_t writersFinished = dispatch_group_create();
    __block BOOL anyAudio = NO;
    dispatch_async(_writerQueue, ^{
        [self startWritersIfReady:YES];
        [self finishLive];
        self.finalized = YES;
        anyAudio = self.writersStarted;
        for (AVAssetWriter *writer in @[self.systemWriter, self.microphoneWriter]) {
            if (writer.status != AVAssetWriterStatusWriting) continue;
            if (!anyAudio) { [writer cancelWriting]; continue; }
            [writer.inputs.firstObject markAsFinished];
            dispatch_group_enter(writersFinished);
            [writer finishWritingWithCompletionHandler:^{ (void)self; dispatch_group_leave(writersFinished); }];
        }
        dispatch_semaphore_signal(queueDrained);
    });

    if (dispatch_semaphore_wait(queueDrained, dispatch_time(DISPATCH_TIME_NOW, kWriterQueueTimeoutNs)) != 0) {
        atomic_store(&_liveFailed, 1); // the last live chunk was not published
        [problems addObject:@"audio writer queue did not drain within 15 s; audio files were not closed"];
    } else if (dispatch_group_wait(writersFinished, dispatch_time(DISPATCH_TIME_NOW, kWriterFinishTimeoutNs)) != 0) {
        [problems addObject:@"audio files did not finish closing within 30 s"];
    } else if (!anyAudio) {
        [problems addObject:@"no audio arrived before stop"];
    } else {
        for (AVAssetWriter *writer in @[_systemWriter, _microphoneWriter]) if (writer.status == AVAssetWriterStatusFailed) {
            [problems addObject:[NSString stringWithFormat:@"%@ audio file did not close: %@", writer == _systemWriter ? @"system" : @"microphone", writer.error.localizedDescription ?: @"unknown error"]];
        }
    }

    if (problems.count > 0) {
        _stopError = [problems componentsJoinedByString:@"; "];
        [self log:[NSString stringWithFormat:@"cleanup problem: %@", _stopError]];
    } else {
        [self log:@"capture stopped and CAF writers closed"];
    }
    if (atomic_load(&_state) != HUSHPIN_CAPTURE_FAILED) atomic_store(&_state, HUSHPIN_CAPTURE_STOPPED);
    *error = _stopError;
    return _stopError == nil;
}

- (NSString *)copyFailure { @synchronized (self) { return _failure; } }

- (int)copyMicrophoneDevice:(char *)device length:(size_t)deviceLength problem:(char *)problem length:(size_t)problemLength {
    @synchronized (self) {
        copy_string(device, deviceLength, _microphoneDevice);
        copy_string(problem, problemLength, _microphoneProblem);
        return _microphoneProblem != nil;
    }
}

- (int)captureState { return atomic_load(&_state); }

- (int)microphoneAvailable { uint64_t last = atomic_load(&_lastMicrophoneSampleNs); return last != 0 && now_ns() - last < 2 * NSEC_PER_SEC; }

- (long long)liveChunksReady { return atomic_load(&_liveChunksReady); }

- (int)liveFailed { return atomic_load(&_liveFailed); }

- (void)dealloc { if (_pendingMicrophone) CFRelease(_pendingMicrophone); [_logFile closeFile]; }
@end

static OSStatus HushpinDefaultInputListener(AudioObjectID object, UInt32 count, const AudioObjectPropertyAddress addresses[], void *context) {
    [(__bridge HushpinCaptureSession *)context defaultInputDidChange];
    return noErr;
}

struct HushpinCapture { void *session; };

HushpinCapture *hushpin_capture_start(const char *system_path, const char *microphone_path, const char *log_path, const char *live_chunk_dir, double live_chunk_seconds, char *error_buffer, size_t error_buffer_len) {
    @autoreleasepool {
        NSString *error = nil;
        NSString *liveDirectory = live_chunk_dir ? [NSString stringWithUTF8String:live_chunk_dir] : nil;
        HushpinCaptureSession *session = [[HushpinCaptureSession alloc] initWithSystemPath:[NSString stringWithUTF8String:system_path] microphonePath:[NSString stringWithUTF8String:microphone_path] logPath:[NSString stringWithUTF8String:log_path] liveDirectory:liveDirectory liveChunkSeconds:live_chunk_seconds error:&error];
        if (session == nil || ![session start:&error]) { set_error(error_buffer, error_buffer_len, error ?: @"cannot start audio capture"); return NULL; }

        hushpin_power_watch_start();
        HushpinCapture *capture = calloc(1, sizeof(*capture));
        capture->session = CFBridgingRetain(session);
        return capture;
    }
}

// Test support: a capture session without ScreenCaptureKit, fed synthetic audio.
HushpinCapture *hushpin_capture_test_start(const char *system_path, const char *microphone_path, const char *log_path, const char *live_chunk_dir, double live_chunk_seconds, char *error_buffer, size_t error_buffer_len) {
    @autoreleasepool {
        NSString *error = nil;
        HushpinCaptureSession *session = [[HushpinCaptureSession alloc] initWithSystemPath:@(system_path) microphonePath:@(microphone_path) logPath:@(log_path) liveDirectory:live_chunk_dir ? @(live_chunk_dir) : nil liveChunkSeconds:live_chunk_seconds error:&error];
        if (session == nil) { set_error(error_buffer, error_buffer_len, error); return NULL; }
        HushpinCapture *capture = calloc(1, sizeof(*capture));
        capture->session = (void *)CFBridgingRetain(session);
        return capture;
    }
}

// Appends `seconds` of a quiet tone in 100 ms buffers: system as 48 kHz stereo, microphone as 24 kHz mono.
void hushpin_capture_test_feed(HushpinCapture *capture, int microphone, double start_seconds, double seconds) {
    @autoreleasepool {
        HushpinCaptureSession *session = (__bridge HushpinCaptureSession *)capture->session;
        double rate = microphone ? 24000 : 48000;
        AVAudioFormat *format = [[AVAudioFormat alloc] initWithCommonFormat:AVAudioPCMFormatFloat32 sampleRate:rate channels:microphone ? 1 : 2 interleaved:NO];
        AVAssetWriterInput *input = microphone ? session.microphoneInput : session.systemInput;
        AVAudioFrameCount frames = (AVAudioFrameCount)(rate / 10);
        for (int i = 0; i < (int)llround(seconds * 10); i++) {
            AVAudioPCMBuffer *buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:frames];
            buffer.frameLength = frames;
            for (AVAudioChannelCount channel = 0; channel < format.channelCount; channel++) for (AVAudioFrameCount f = 0; f < frames; f++) buffer.floatChannelData[channel][f] = 0.1f * sinf(f * 0.05f);
            CMSampleBufferRef sample = NULL;
            CMAudioSampleBufferCreateWithPacketDescriptions(kCFAllocatorDefault, NULL, false, NULL, NULL, format.formatDescription, frames, CMTimeMakeWithSeconds(start_seconds + i / 10.0, 48000), NULL, &sample);
            CMSampleBufferSetDataBufferFromAudioBufferList(sample, kCFAllocatorDefault, kCFAllocatorDefault, 0, buffer.audioBufferList);
            for (int wait = 0; wait < 1000 && !input.readyForMoreMediaData; wait++) usleep(1000); // real time is slower than this loop
            dispatch_sync(session.writerQueue, ^{ [session appendSample:sample type:microphone ? SCStreamOutputTypeMicrophone : SCStreamOutputTypeAudio]; });
            CFRelease(sample);
        }
    }
}

void hushpin_capture_test_fail(HushpinCapture *capture, const char *message, int stream_ended) {
    HushpinCaptureSession *session = (__bridge HushpinCaptureSession *)capture->session;
    if (stream_ended) [session stream:session.stream didStopWithError:[NSError errorWithDomain:@"test" code:1 userInfo:@{ NSLocalizedDescriptionKey: @(message) }]];
    else [session markFailure:@(message)];
}

int hushpin_capture_stop(HushpinCapture *capture, char *error_buffer, size_t error_buffer_len) {
    @autoreleasepool {
        NSString *error = nil;
        BOOL okay = [(__bridge HushpinCaptureSession *)capture->session stop:&error];
        if (!okay) set_error(error_buffer, error_buffer_len, error ?: @"cannot stop audio capture");
        return okay ? 0 : -1;
    }
}

int hushpin_capture_copy_failure(HushpinCapture *capture, char *buffer, size_t length) {
    @autoreleasepool {
        NSString *failure = [(__bridge HushpinCaptureSession *)capture->session copyFailure];
        copy_string(buffer, length, failure);
        return failure != nil;
    }
}

int hushpin_capture_microphone_status(HushpinCapture *capture, char *device, size_t device_len, char *problem, size_t problem_len) {
    return [(__bridge HushpinCaptureSession *)capture->session copyMicrophoneDevice:device length:device_len problem:problem length:problem_len];
}

int hushpin_capture_state(HushpinCapture *capture) { return [(__bridge HushpinCaptureSession *)capture->session captureState]; }

int hushpin_capture_microphone_available(HushpinCapture *capture) { return [(__bridge HushpinCaptureSession *)capture->session microphoneAvailable]; }

long long hushpin_capture_live_chunks_ready(HushpinCapture *capture) { return [(__bridge HushpinCaptureSession *)capture->session liveChunksReady]; }

int hushpin_capture_live_failed(HushpinCapture *capture) { return [(__bridge HushpinCaptureSession *)capture->session liveFailed]; }

void hushpin_capture_deinit(HushpinCapture *capture) { if (capture) { CFBridgingRelease(capture->session); free(capture); } }

// System sleep. IORegisterForSystemPower delivers on our own queue; the callback only records the request.
// Sleep is acknowledged once the owner has closed the audio files, or after a fallback well inside the
// OS's 30-second limit. Shutdown and restart arrive as SIGTERM/SIGHUP instead, so they are handled by the CLI.
static io_connect_t power_root = MACH_PORT_NULL;
static atomic_int power_sleep_requested;
static atomic_long power_pending_notification; // 0 when none
static const int64_t kSleepAcknowledgeFallbackNs = 20 * NSEC_PER_SEC;

static void power_allow_pending(void) {
    long notification = atomic_exchange(&power_pending_notification, 0);
    if (notification != 0) IOAllowPowerChange(power_root, notification);
}

static void power_callback(void *refcon, io_service_t service, natural_t type, void *argument) {
    if (type == kIOMessageCanSystemSleep) {
        IOAllowPowerChange(power_root, (long)argument);
    } else if (type == kIOMessageSystemWillSleep) {
        atomic_store(&power_pending_notification, (long)argument);
        atomic_store(&power_sleep_requested, 1);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, kSleepAcknowledgeFallbackNs), dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ power_allow_pending(); });
    }
}

void hushpin_power_watch_start(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        IONotificationPortRef port = NULL;
        io_object_t notifier = 0;
        power_root = IORegisterForSystemPower(NULL, &port, power_callback, &notifier);
        if (power_root == MACH_PORT_NULL) return;
        IONotificationPortSetDispatchQueue(port, dispatch_queue_create("com.hushpin.power", DISPATCH_QUEUE_SERIAL));
    });
}

int hushpin_power_sleep_requested(void) { return atomic_load(&power_sleep_requested); }

void hushpin_power_allow_sleep(void) { power_allow_pending(); }
