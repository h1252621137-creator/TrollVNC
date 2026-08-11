/*
 This file is part of TrollVNC
 Copyright (c) 2025 82Flex <82flex@gmail.com> and contributors

 This program is free software; you can redistribute it and/or modify
 it under the terms of the GNU General Public License version 2.
*/

#ifndef H264Encoder_h
#define H264Encoder_h

#import <CoreMedia/CoreMedia.h>
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/** One complete Annex-B H.264 access unit. Key frames include SPS/PPS. */
@interface TVH264AccessUnit : NSObject

@property(nonatomic, copy, readonly) NSData *data;
@property(nonatomic, assign, readonly) CMTime presentationTimeStamp;
@property(nonatomic, assign, readonly, getter=isKeyFrame) BOOL keyFrame;
@property(nonatomic, assign, readonly) uint64_t sequenceNumber;

@end

typedef void (^TVH264AccessUnitHandler)(TVH264AccessUnit *accessUnit);

/**
 A low-latency H.264 encoder backed exclusively by the iOS hardware encoder.

 Input CVPixelBuffers are submitted directly to VideoToolbox. If hardware H.264
 is unavailable, startWithError: fails rather than silently falling back to a
 software encoder.
 */
@interface H264Encoder : NSObject

- (instancetype)initWithWidth:(int32_t)width
                        height:(int32_t)height
             expectedFrameRate:(int32_t)expectedFrameRate
                averageBitRate:(int32_t)averageBitRate
             keyFrameInterval:(int32_t)keyFrameInterval
                 outputHandler:(TVH264AccessUnitHandler)outputHandler NS_DESIGNATED_INITIALIZER;

- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;

@property(nonatomic, assign, readonly, getter=isRunning) BOOL running;
@property(nonatomic, assign, readonly, getter=isHardwareAccelerated) BOOL hardwareAccelerated;
@property(nonatomic, assign, readonly) int32_t width;
@property(nonatomic, assign, readonly) int32_t height;
@property(nonatomic, assign, readonly) int32_t averageBitRate;
@property(nonatomic, assign, readonly) uint64_t encodedFrameCount;
@property(nonatomic, assign, readonly) uint64_t droppedFrameCount;

/** Creates and prepares the required-hardware VideoToolbox session. */
- (BOOL)startWithError:(NSError * _Nullable * _Nullable)error;

/** Submits the CVPixelBuffer contained by sampleBuffer without a CPU copy. */
- (BOOL)encodeSampleBuffer:(CMSampleBufferRef)sampleBuffer;

/** Applies a new target bitrate without recreating the encoder. */
- (BOOL)updateAverageBitRate:(int32_t)averageBitRate error:(NSError * _Nullable * _Nullable)error;

/** Forces the next accepted input frame to be an IDR frame. */
- (void)requestKeyFrame;

/** Flushes pending frames and releases the VideoToolbox session. */
- (void)invalidate;

@end

NS_ASSUME_NONNULL_END

#endif /* H264Encoder_h */
