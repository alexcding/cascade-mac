#import <AVFoundation/AVFoundation.h>
#import <Foundation/Foundation.h>

#import <UserNotifications/UserNotifications.h>

// A status read must never prompt. Only an explicit request or Record can do that.
int cascade_mic_access(void) {
    if (![NSBundle.mainBundle objectForInfoDictionaryKey:@"NSMicrophoneUsageDescription"]) return -2;
    switch ([AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio]) {
        case AVAuthorizationStatusAuthorized: return 1;
        case AVAuthorizationStatusNotDetermined: return 0;
        case AVAuthorizationStatusRestricted: return -3;
        default: return -1;
    }
}

typedef void (*AccessReply)(void *, bool);
void cascade_mic_request(void *context, AccessReply reply) {
    if (cascade_mic_access() != 0) {
        reply(context, cascade_mic_access() == 1);
        return;
    }
    [AVCaptureDevice requestAccessForMediaType:AVMediaTypeAudio completionHandler:^(BOOL allowed) {
        reply(context, allowed);
    }];
}

void cascade_review_audio(void *context, AccessReply reply) {
    if (!NSBundle.mainBundle.bundleIdentifier) { reply(context, false); return; }
    [UNUserNotificationCenter.currentNotificationCenter getNotificationSettingsWithCompletionHandler:^(UNNotificationSettings *settings) {
        reply(context, settings.authorizationStatus == UNAuthorizationStatusAuthorized &&
                       settings.soundSetting == UNNotificationSettingEnabled);
    }];
}

int cascade_mic_status(void) {
    int status = cascade_mic_access();
    if (!status) {
        [AVCaptureDevice requestAccessForMediaType:AVMediaTypeAudio completionHandler:^(BOOL allowed) { (void)allowed; }];
    }
    return status;
}

void *cascade_mic_begin(const char *path) {
    NSURL *url = [NSURL fileURLWithPath:[NSString stringWithUTF8String:path]];
    NSDictionary *settings = @{AVFormatIDKey:@(kAudioFormatMPEG4AAC), AVSampleRateKey:@24000,
                               AVNumberOfChannelsKey:@1, AVEncoderBitRateKey:@64000};
    AVAudioRecorder *rec = [[AVAudioRecorder alloc] initWithURL:url settings:settings error:nil];
    if (![rec recordForDuration:60]) return NULL;
    return (__bridge_retained void *)rec;
}

void cascade_mic_stop(void *ptr) {
    AVAudioRecorder *rec = (__bridge_transfer AVAudioRecorder *)ptr;
    [rec stop];
}

#import <VideoToolbox/VideoToolbox.h>
#import <ImageIO/ImageIO.h>

// All calls for a stream are serialized by the Rust owner. An output block
// runs synchronously because asynchronous and temporal processing are disabled.
void *cascade_decoder_new(size_t count, const uint8_t **params, const size_t *lengths) {
    CMVideoFormatDescriptionRef fmt = NULL;
    // The local helper sends one AVC SPS/PPS pair. Paired pages send
    // HEVC parameter sets (VPS, SPS, PPS) through the same bounded decoder.
    OSStatus status = count == 2
        ? CMVideoFormatDescriptionCreateFromH264ParameterSets(NULL, count, params, lengths, 4, &fmt)
        : CMVideoFormatDescriptionCreateFromHEVCParameterSets(NULL, count, params, lengths, 4, NULL, &fmt);
    if (status != noErr) return NULL;
    CMVideoDimensions size = CMVideoFormatDescriptionGetDimensions(fmt);
    VTDecompressionSessionRef session = NULL;
    if (size.width > 0 && size.height > 0 && size.width <= 4096 && size.height <= 4096 && (int64_t)size.width * size.height <= 4194304) {
        NSDictionary *attrs = @{(id)kCVPixelBufferPixelFormatTypeKey:@(kCVPixelFormatType_32BGRA)};
        VTDecompressionSessionCreate(NULL, fmt, NULL, (__bridge CFDictionaryRef)attrs, NULL, &session);
    }
    if (!session) { CFRelease(fmt); return NULL; }
    return (void *)CFBridgingRetain(@[(__bridge_transfer id)fmt, (__bridge_transfer id)session]);
}

void cascade_decoder_free(void *ref) {
    NSArray *pair = CFBridgingRelease(ref);
    VTDecompressionSessionInvalidate((__bridge VTDecompressionSessionRef)pair[1]);
}

typedef uint8_t *(*Allocate)(void *, size_t, size_t);
bool cascade_decode(void *ref, const void *bytes, size_t len, Allocate alloc, void *output) {
    NSArray *pair = (__bridge NSArray *)ref;
    VTDecompressionSessionRef session = (__bridge VTDecompressionSessionRef)pair[1];
    CMBlockBufferRef block = NULL;
    CMSampleBufferRef sample = NULL;
    if (CMBlockBufferCreateWithMemoryBlock(NULL, NULL, len, NULL, NULL, 0, len, 0, &block)) return false;
    if (!CMBlockBufferReplaceDataBytes(bytes, block, 0, len))
        CMSampleBufferCreateReady(NULL, block, (__bridge CMFormatDescriptionRef)pair[0],
                                  1, 0, NULL, 1, &len, &sample);
    CFRelease(block);
    if (!sample) return false;
    __block bool ok = false;
    OSStatus status = VTDecompressionSessionDecodeFrameWithOutputHandler(session, sample, 0, NULL,
        ^(OSStatus err, VTDecodeInfoFlags flags, CVImageBufferRef image, CMTime pts, CMTime dur) {
            (void)flags; (void)pts; (void)dur;
            if (err || !image || CVPixelBufferGetPixelFormatType(image) != kCVPixelFormatType_32BGRA) return;
            size_t w = CVPixelBufferGetWidth(image), h = CVPixelBufferGetHeight(image);
            if (w > 4096 || h > 4096 || w * h > 4194304 || CVPixelBufferLockBaseAddress(image, kCVPixelBufferLock_ReadOnly)) return;
            uint8_t *dest = alloc(output,w,h);
            const uint8_t *base = CVPixelBufferGetBaseAddress(image);
            if (dest && base) {
                for (size_t y = 0; y < h; y++) {
                    const uint8_t *row = base + y * CVPixelBufferGetBytesPerRow(image);
                    for (size_t x = 0; x < w; x++,row+=4,dest+=4) {
                        dest[0]=row[2]; dest[1]=row[1]; dest[2]=row[0]; dest[3]=255;
                    }
                }
                ok = true;
            }
            CVPixelBufferUnlockBaseAddress(image, kCVPixelBufferLock_ReadOnly);
        });
    CFRelease(sample);
    return !status && ok;
}

bool cascade_png(const void *bytes, size_t len, Allocate alloc, void *output, bool thumbnail) {
    @autoreleasepool {
    NSData *data = [NSData dataWithBytesNoCopy:(void *)bytes length:len freeWhenDone:NO];
    CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
    if (!source) return false;
    NSDictionary *props = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(source, 0, NULL));
    size_t w=[props[(id)kCGImagePropertyPixelWidth] unsignedIntegerValue];
    size_t h=[props[(id)kCGImagePropertyPixelHeight] unsignedIntegerValue];
    CGImageRef image=NULL;
    uint8_t *dest=NULL;
    if (thumbnail) {
        if (w && h && w <= 16384 && h <= 16384 && w*h <= 64000000) {
            NSDictionary *options=@{(id)kCGImageSourceCreateThumbnailFromImageAlways:@YES,
                                    (id)kCGImageSourceCreateThumbnailWithTransform:@YES,
                                    (id)kCGImageSourceThumbnailMaxPixelSize:@64};
            image=CGImageSourceCreateThumbnailAtIndex(source, 0, (__bridge CFDictionaryRef)options);
            if (image) {
                w=CGImageGetWidth(image);
                h=CGImageGetHeight(image);
                if (w<=64 && h<=64) dest=alloc(output,w,h);
            }
        }
    } else {
        dest=alloc(output,w,h);
        if (dest) image=CGImageSourceCreateImageAtIndex(source, 0, NULL);
    }
    CFRelease(source);
    if (!image) return false;
    if (!dest) { CGImageRelease(image); return false; }
    CGColorSpaceRef space=CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef ctx=CGBitmapContextCreate(dest,w,h,8,w*4,space,(CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    CGColorSpaceRelease(space);
    if (ctx) {
        CGContextDrawImage(ctx,CGRectMake(0,0,w,h),image);
        CGContextRelease(ctx);
    }
    CGImageRelease(image);
    return ctx != NULL;
    }
}
