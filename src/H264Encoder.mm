/*
 This file is part of TrollVNC
 Copyright (c) 2025 82Flex <82flex@gmail.com> and contributors

 This program is free software; you can redistribute it and/or modify
 it under the terms of the GNU General Public License version 2.
*/

#import "H264Encoder.h"

#import <TargetConditionals.h>
#import <VideoToolbox/VideoToolbox.h>
#import <atomic>

static NSString *const TVH264EncoderErrorDomain = @"com.82flex.trollvnc.h264";

typedef NS_ENUM(NSInteger, TVH264EncoderErrorCode) {
    TVH264EncoderErrorInvalidConfiguration = 1,
    TVH264EncoderErrorSessionCreation,
    TVH264EncoderErrorPropertyConfiguration,
    TVH264EncoderErrorHardwareUnavailable,
    TVH264EncoderErrorPrepare,
    TVH264EncoderErrorBitRate,
};

static NSError *TVH264Error(TVH264EncoderErrorCode code, OSStatus status, NSString *message) {
    return [NSError errorWithDomain:TVH264EncoderErrorDomain
                               code:code
                           userInfo:@{
                               NSLocalizedDescriptionKey : message,
                               @"OSStatus" : @(status),
                           }];
}

static BOOL TVH264SampleIsKeyFrame(CMSampleBufferRef sampleBuffer) {
    CFArrayRef attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, false);
    if (!attachments || CFArrayGetCount(attachments) == 0)
        return YES;

    CFDictionaryRef attachment = (CFDictionaryRef)CFArrayGetValueAtIndex(attachments, 0);
    CFBooleanRef notSync = (CFBooleanRef)CFDictionaryGetValue(attachment, kCMSampleAttachmentKey_NotSync);
    return !notSync || !CFBooleanGetValue(notSync);
}

static void TVH264AppendStartCode(NSMutableData *data) {
    static const uint8_t startCode[] = {0x00, 0x00, 0x00, 0x01};
    [data appendBytes:startCode length:sizeof(startCode)];
}

@interface TVH264AccessUnit ()

- (instancetype)initWithData:(NSData *)data
        presentationTimeStamp:(CMTime)presentationTimeStamp
                     keyFrame:(BOOL)keyFrame
               sequenceNumber:(uint64_t)sequenceNumber;

@end

@implementation TVH264AccessUnit

- (instancetype)initWithData:(NSData *)data
        presentationTimeStamp:(CMTime)presentationTimeStamp
                     keyFrame:(BOOL)keyFrame
               sequenceNumber:(uint64_t)sequenceNumber {
    self = [super init];
    if (self) {
        _data = [data copy];
        _presentationTimeStamp = presentationTimeStamp;
        _keyFrame = keyFrame;
        _sequenceNumber = sequenceNumber;
    }
    return self;
}

@end

@class H264Encoder;

static void TVH264CompressionOutputCallback(void *outputCallbackRefCon,
                                            void *sourceFrameRefCon,
                                            OSStatus status,
                                            VTEncodeInfoFlags infoFlags,
                                            CMSampleBufferRef sampleBuffer);

@interface H264Encoder () {
    VTCompressionSessionRef _session;
    TVH264AccessUnitHandler _outputHandler;
    std::atomic_bool _running;
    std::atomic_bool _hardwareAccelerated;
    std::atomic_bool _forceKeyFrame;
    std::atomic_uint_fast64_t _encodedFrameCount;
    std::atomic_uint_fast64_t _droppedFrameCount;
    std::atomic_uint_fast64_t _submittedFrameCount;
    std::atomic_uint_fast64_t _sequenceNumber;
    int32_t _expectedFrameRate;
    int32_t _keyFrameInterval;
}

- (void)handleEncodedSampleBuffer:(CMSampleBufferRef)sampleBuffer;
- (void)noteDroppedFrame;

@end

@implementation H264Encoder

- (instancetype)initWithWidth:(int32_t)width
                        height:(int32_t)height
             expectedFrameRate:(int32_t)expectedFrameRate
                averageBitRate:(int32_t)averageBitRate
              keyFrameInterval:(int32_t)keyFrameInterval
                 outputHandler:(TVH264AccessUnitHandler)outputHandler {
    self = [super init];
    if (self) {
        _width = width;
        _height = height;
        _expectedFrameRate = MAX(1, expectedFrameRate);
        _averageBitRate = MAX(1, averageBitRate);
        _keyFrameInterval = MAX(1, keyFrameInterval);
        _outputHandler = [outputHandler copy];
        _running.store(false);
        _hardwareAccelerated.store(false);
        _forceKeyFrame.store(true);
        _encodedFrameCount.store(0);
        _droppedFrameCount.store(0);
        _submittedFrameCount.store(0);
        _sequenceNumber.store(0);
    }
    return self;
}

- (void)dealloc {
    [self invalidate];
}

- (BOOL)isRunning {
    return _running.load(std::memory_order_acquire);
}

- (BOOL)isHardwareAccelerated {
    return _hardwareAccelerated.load(std::memory_order_acquire);
}

- (uint64_t)encodedFrameCount {
    return _encodedFrameCount.load(std::memory_order_relaxed);
}

- (uint64_t)droppedFrameCount {
    return _droppedFrameCount.load(std::memory_order_relaxed);
}

- (BOOL)setCompressionProperty:(CFStringRef)key value:(CFTypeRef)value error:(NSError **)error {
    OSStatus status = VTSessionSetProperty(_session, key, value);
    if (status == noErr)
        return YES;
    if (error) {
        *error = TVH264Error(TVH264EncoderErrorPropertyConfiguration, status,
                             [NSString stringWithFormat:@"Failed to configure VideoToolbox property %@", key]);
    }
    return NO;
}

- (BOOL)startWithError:(NSError **)error {
    if (self.running)
        return YES;
    if (_width <= 0 || _height <= 0 || _averageBitRate <= 0) {
        if (error)
            *error = TVH264Error(TVH264EncoderErrorInvalidConfiguration, paramErr,
                                 @"Invalid H.264 encoder dimensions or bitrate");
        return NO;
    }

#if TARGET_OS_SIMULATOR
    if (error)
        *error = TVH264Error(TVH264EncoderErrorHardwareUnavailable, -1,
                             @"The iOS Simulator does not expose the required hardware H.264 encoder");
    return NO;
#else
    NSMutableDictionary *encoderSpecification = [@{
        (__bridge NSString *)kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder : @YES,
    } mutableCopy];
    if (@available(iOS 15.0, *)) {
        encoderSpecification[(__bridge NSString *)kVTVideoEncoderSpecification_EnableLowLatencyRateControl] = @YES;
    }
    OSStatus status = VTCompressionSessionCreate(kCFAllocatorDefault, _width, _height, kCMVideoCodecType_H264,
                                                  (__bridge CFDictionaryRef)encoderSpecification, NULL, NULL,
                                                  TVH264CompressionOutputCallback, (__bridge void *)self, &_session);
    if (status != noErr || !_session) {
        if (error)
            *error = TVH264Error(TVH264EncoderErrorSessionCreation, status,
                                 @"Unable to create the required hardware H.264 encoder");
        return NO;
    }

    NSError *propertyError = nil;
    if (![self setCompressionProperty:kVTCompressionPropertyKey_RealTime value:kCFBooleanTrue error:&propertyError] ||
        ![self setCompressionProperty:kVTCompressionPropertyKey_AllowFrameReordering value:kCFBooleanFalse
                                 error:&propertyError] ||
        ![self setCompressionProperty:kVTCompressionPropertyKey_ProfileLevel
                                 value:kVTProfileLevel_H264_High_AutoLevel
                                 error:&propertyError] ||
        ![self setCompressionProperty:kVTCompressionPropertyKey_ExpectedFrameRate
                                 value:(__bridge CFNumberRef)@(_expectedFrameRate)
                                 error:&propertyError] ||
        ![self updateAverageBitRate:_averageBitRate error:&propertyError]) {
        if (error)
            *error = propertyError;
        [self invalidate];
        return NO;
    }

    CFTypeRef hardwareValue = NULL;
    status = VTSessionCopyProperty(_session, kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder,
                                   kCFAllocatorDefault, &hardwareValue);
    BOOL hardware = status == noErr && hardwareValue && CFGetTypeID(hardwareValue) == CFBooleanGetTypeID() &&
                    CFBooleanGetValue((CFBooleanRef)hardwareValue);
    if (hardwareValue)
        CFRelease(hardwareValue);
    if (!hardware) {
        if (error)
            *error = TVH264Error(TVH264EncoderErrorHardwareUnavailable, status,
                                 @"VideoToolbox did not activate a hardware H.264 encoder");
        [self invalidate];
        return NO;
    }

    status = VTCompressionSessionPrepareToEncodeFrames(_session);
    if (status != noErr) {
        if (error)
            *error = TVH264Error(TVH264EncoderErrorPrepare, status, @"Unable to prepare the H.264 encoder");
        [self invalidate];
        return NO;
    }

    _hardwareAccelerated.store(true, std::memory_order_release);
    _running.store(true, std::memory_order_release);
    _forceKeyFrame.store(true, std::memory_order_release);
    return YES;
#endif
}

- (BOOL)updateAverageBitRate:(int32_t)averageBitRate error:(NSError **)error {
    if (averageBitRate <= 0) {
        if (error)
            *error = TVH264Error(TVH264EncoderErrorBitRate, paramErr, @"H.264 bitrate must be positive");
        return NO;
    }
    _averageBitRate = averageBitRate;
    if (!_session)
        return YES;

    NSNumber *bitRate = @(averageBitRate);
    if (![self setCompressionProperty:kVTCompressionPropertyKey_AverageBitRate
                                value:(__bridge CFNumberRef)bitRate
                                error:error])
        return NO;

    // Limit short bursts to roughly 1.5x the target bitrate over one second.
    NSArray<NSNumber *> *limits = @[@((averageBitRate * 3) / 16), @1];
    return [self setCompressionProperty:kVTCompressionPropertyKey_DataRateLimits
                                  value:(__bridge CFArrayRef)limits
                                  error:error];
}

- (BOOL)encodeSampleBuffer:(CMSampleBufferRef)sampleBuffer {
    if (!sampleBuffer || !self.running || !_session)
        return NO;

    CVPixelBufferRef pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer);
    if (!pixelBuffer || CVPixelBufferGetWidth(pixelBuffer) != (size_t)_width ||
        CVPixelBufferGetHeight(pixelBuffer) != (size_t)_height) {
        _droppedFrameCount.fetch_add(1, std::memory_order_relaxed);
        return NO;
    }

    CMTime pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer);
    CMTime duration = CMSampleBufferGetDuration(sampleBuffer);
    if (!CMTIME_IS_VALID(pts))
        pts = CMClockGetTime(CMClockGetHostTimeClock());
    if (!CMTIME_IS_VALID(duration) || CMTIME_IS_INDEFINITE(duration))
        duration = CMTimeMake(1, _expectedFrameRate);

    CFDictionaryRef frameProperties = NULL;
    NSDictionary *forceProperties = nil;
    uint64_t submittedFrame = _submittedFrameCount.fetch_add(1, std::memory_order_relaxed) + 1;
    BOOL periodicKeyFrame = _keyFrameInterval > 0 && submittedFrame % (uint64_t)_keyFrameInterval == 0;
    if (_forceKeyFrame.exchange(false, std::memory_order_acq_rel) || periodicKeyFrame) {
        forceProperties = @{(__bridge NSString *)kVTEncodeFrameOptionKey_ForceKeyFrame : @YES};
        frameProperties = (__bridge CFDictionaryRef)forceProperties;
    }

    VTEncodeInfoFlags flags = 0;
    OSStatus status = VTCompressionSessionEncodeFrame(_session, pixelBuffer, pts, duration, frameProperties, NULL,
                                                       &flags);
    if (status != noErr || (flags & kVTEncodeInfo_FrameDropped)) {
        _droppedFrameCount.fetch_add(1, std::memory_order_relaxed);
        if (status != noErr)
            _forceKeyFrame.store(true, std::memory_order_release);
        return NO;
    }
    return YES;
}

- (void)requestKeyFrame {
    _forceKeyFrame.store(true, std::memory_order_release);
}

- (void)handleEncodedSampleBuffer:(CMSampleBufferRef)sampleBuffer {
    if (!sampleBuffer || !CMSampleBufferDataIsReady(sampleBuffer)) {
        _droppedFrameCount.fetch_add(1, std::memory_order_relaxed);
        return;
    }

    BOOL keyFrame = TVH264SampleIsKeyFrame(sampleBuffer);
    CMFormatDescriptionRef format = CMSampleBufferGetFormatDescription(sampleBuffer);
    size_t nalLengthFieldBytes = 4;
    NSMutableData *annexB = [NSMutableData data];

    if (keyFrame && format) {
        const uint8_t *parameterSet = NULL;
        size_t parameterSetSize = 0;
        size_t parameterSetCount = 0;
        OSStatus status = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
            format, 0, &parameterSet, &parameterSetSize, &parameterSetCount, &nalLengthFieldBytes);
        if (status == noErr) {
            for (size_t index = 0; index < parameterSetCount; ++index) {
                status = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    format, index, &parameterSet, &parameterSetSize, NULL, &nalLengthFieldBytes);
                if (status != noErr)
                    break;
                TVH264AppendStartCode(annexB);
                [annexB appendBytes:parameterSet length:parameterSetSize];
            }
        }
    }

    CMBlockBufferRef blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer);
    if (!blockBuffer || nalLengthFieldBytes == 0 || nalLengthFieldBytes > 4) {
        _droppedFrameCount.fetch_add(1, std::memory_order_relaxed);
        return;
    }

    size_t totalLength = CMBlockBufferGetDataLength(blockBuffer);
    NSMutableData *avcc = [NSMutableData dataWithLength:totalLength];
    OSStatus status = CMBlockBufferCopyDataBytes(blockBuffer, 0, totalLength, avcc.mutableBytes);
    if (status != kCMBlockBufferNoErr) {
        _droppedFrameCount.fetch_add(1, std::memory_order_relaxed);
        return;
    }

    const uint8_t *bytes = (const uint8_t *)avcc.bytes;
    size_t offset = 0;
    while (offset + nalLengthFieldBytes <= totalLength) {
        uint32_t nalLength = 0;
        for (size_t index = 0; index < nalLengthFieldBytes; ++index)
            nalLength = (nalLength << 8) | bytes[offset + index];
        offset += nalLengthFieldBytes;
        if (nalLength == 0 || offset + nalLength > totalLength) {
            _droppedFrameCount.fetch_add(1, std::memory_order_relaxed);
            return;
        }
        TVH264AppendStartCode(annexB);
        [annexB appendBytes:bytes + offset length:nalLength];
        offset += nalLength;
    }
    if (offset != totalLength || annexB.length == 0) {
        _droppedFrameCount.fetch_add(1, std::memory_order_relaxed);
        return;
    }

    uint64_t sequence = _sequenceNumber.fetch_add(1, std::memory_order_relaxed) + 1;
    _encodedFrameCount.fetch_add(1, std::memory_order_relaxed);
    TVH264AccessUnit *accessUnit =
        [[TVH264AccessUnit alloc] initWithData:annexB
                        presentationTimeStamp:CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
                                     keyFrame:keyFrame
                               sequenceNumber:sequence];
    if (_outputHandler)
        _outputHandler(accessUnit);
}

- (void)noteDroppedFrame {
    _droppedFrameCount.fetch_add(1, std::memory_order_relaxed);
}

- (void)invalidate {
    VTCompressionSessionRef session = _session;
    if (!session)
        return;

    _running.store(false, std::memory_order_release);
    VTCompressionSessionCompleteFrames(session, kCMTimeInvalid);
    VTCompressionSessionInvalidate(session);
    CFRelease(session);
    _session = NULL;
    _hardwareAccelerated.store(false, std::memory_order_release);
}

@end

static void TVH264CompressionOutputCallback(void *outputCallbackRefCon,
                                            void *sourceFrameRefCon,
                                            OSStatus status,
                                            VTEncodeInfoFlags infoFlags,
                                            CMSampleBufferRef sampleBuffer) {
    (void)sourceFrameRefCon;
    H264Encoder *encoder = (__bridge H264Encoder *)outputCallbackRefCon;
    if (!encoder)
        return;
    if (status != noErr || (infoFlags & kVTEncodeInfo_FrameDropped) || !sampleBuffer) {
        [encoder noteDroppedFrame];
        return;
    }
    [encoder handleEncodedSampleBuffer:sampleBuffer];
}
