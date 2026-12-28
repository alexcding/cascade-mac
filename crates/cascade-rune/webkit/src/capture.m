// A paired viewer can see only the requested WKWebView, never the host window.
#import <WebKit/WebKit.h>
#import <VideoToolbox/VideoToolbox.h>
#import <CommonCrypto/CommonDigest.h>

static NSData *encodePage(CGImageRef image, size_t width, size_t height, NSString *previous) {
    CVPixelBufferRef pixel = NULL;
    NSDictionary *attrs = @{(id)kCVPixelBufferCGImageCompatibilityKey:@YES,
                            (id)kCVPixelBufferCGBitmapContextCompatibilityKey:@YES,
                            (id)kCVPixelBufferIOSurfacePropertiesKey:@{}};
    if (CVPixelBufferCreate(NULL,width,height,kCVPixelFormatType_32BGRA,
                            (__bridge CFDictionaryRef)attrs,&pixel)) return nil;
    if (CVPixelBufferLockBaseAddress(pixel,0)) { CVPixelBufferRelease(pixel); return nil; }
    CGColorSpaceRef rgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef ctx = CGBitmapContextCreate(CVPixelBufferGetBaseAddress(pixel),width,height,8,
        CVPixelBufferGetBytesPerRow(pixel),rgb,(CGBitmapInfo)kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
    CGColorSpaceRelease(rgb);
    if (!ctx) {
        CVPixelBufferUnlockBaseAddress(pixel,0);
        CVPixelBufferRelease(pixel);
        return nil;
    }
    // Compare actual rendered pixels before the lossy encoder. Clear row padding
    // as well, so bytes from a reused IOSurface never affect the comparison.
    size_t count = height * CVPixelBufferGetBytesPerRow(pixel);
    void *base = CVPixelBufferGetBaseAddress(pixel);
    memset(base, 0, count);
    CGContextDrawImage(ctx,CGRectMake(0,0,width,height),image);
    CGContextRelease(ctx);
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(base, (CC_LONG)count, digest);
    NSString *pixels = [[NSData dataWithBytes:digest length:sizeof(digest)] base64EncodedStringWithOptions:0];
    CVPixelBufferUnlockBaseAddress(pixel,0);
    if ([pixels isEqualToString:previous]) {
        CVPixelBufferRelease(pixel);
        return [NSJSONSerialization dataWithJSONObject:@{@"_pixels":pixels,@"unchanged":@YES} options:0 error:nil];
    }
    VTCompressionSessionRef encoder = NULL;
    __block NSData *reply = nil;
    if (!VTCompressionSessionCreate(NULL,(int32_t)width,(int32_t)height,kCMVideoCodecType_HEVC,
                                            NULL,NULL,NULL,NULL,NULL,&encoder)) {
        VTSessionSetProperty(encoder,kVTCompressionPropertyKey_RealTime,kCFBooleanTrue);
        VTSessionSetProperty(encoder,kVTCompressionPropertyKey_AllowFrameReordering,kCFBooleanFalse);
        VTCompressionSessionEncodeFrameWithOutputHandler(encoder,pixel,kCMTimeZero,kCMTimeInvalid,NULL,NULL,
            ^(OSStatus err, VTEncodeInfoFlags flags, CMSampleBufferRef sample) {
                if (err || !sample || flags & kVTEncodeInfo_FrameDropped) return;
                @autoreleasepool {
                    CMFormatDescriptionRef format=CMSampleBufferGetFormatDescription(sample);
                    CMBlockBufferRef block=CMSampleBufferGetDataBuffer(sample);
                    if (!block || !format) return;
                    size_t len=CMBlockBufferGetDataLength(block);
                    if (len==0 || len>4*1024*1024) return;
                    NSMutableData *packet=[NSMutableData dataWithLength:len];
                    if (CMBlockBufferCopyDataBytes(block,0,len,packet.mutableBytes)) return;
                    NSMutableArray *sets=[NSMutableArray array];
                    size_t count=1;
                    for (size_t i=0;i<count;i++) {
                        const uint8_t *p=NULL;
                        size_t n=0;
                        int header=0;
                        if (CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(format,i,&p,&n,&count,&header)
                            || header!=4 || count<3 || count>8 || !p || n==0 || n>65535) return;
                        [sets addObject:[[NSData dataWithBytes:p length:n] base64EncodedStringWithOptions:0]];
                    }
                    reply=[NSJSONSerialization dataWithJSONObject:@{@"packet":[packet base64EncodedStringWithOptions:0],
                        @"parameters":sets,@"_pixels":pixels} options:0 error:nil];
                }
            });
        VTCompressionSessionCompleteFrames(encoder,kCMTimeInvalid);
        VTCompressionSessionInvalidate(encoder);
        CFRelease(encoder);
    }
    CVPixelBufferRelease(pixel);
    return reply;
}

typedef void (*CaptureResult)(void *,const void *,size_t);
void cascade_capture(WKWebView *view, uint32_t width, uint32_t height, NSString *previous, void *opaque, CaptureResult done) {
    CGSize size=view.bounds.size;
    if (size.width<1 || size.height<1) { done(opaque,NULL,0); return; }
    double ratio=MIN(width/size.width,height/size.height);
    size_t w=(size_t)(ratio*size.width)&~1UL,h=(size_t)(ratio*size.height)&~1UL;
    if (w<64 || h<64 || w>2048 || h>2048) { done(opaque,NULL,0); return; }
    WKSnapshotConfiguration *config=[WKSnapshotConfiguration new];
    config.snapshotWidth=@(w);
    config.afterScreenUpdates=YES;
    [view takeSnapshotWithConfiguration:config completionHandler:^(NSImage *snapshot, NSError *error){
        CGImageRef image=[snapshot CGImageForProposedRect:NULL context:nil hints:nil];
        if (error || !image) { done(opaque,NULL,0); return; }
        CGImageRetain(image);
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY,0),^{
            @autoreleasepool {
                NSData *data=encodePage(image,w,h,previous);
                CGImageRelease(image);
                done(opaque,data.bytes,data.length);
            }
        });
    }];
}
