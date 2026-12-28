// One system picker selection, owned by one live call. There is no capture stream.
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#import <ImageIO/ImageIO.h>

typedef void (^PickerReply)(int);
typedef void (^FrameReply)(const unsigned char *, size_t, uint32_t, uint32_t);

@interface CascadeDisplay : NSObject <SCContentSharingPickerObserver>
@property(nonatomic, strong) SCContentFilter *source;
@property(nonatomic, strong) SCContentSharingPickerConfiguration *previous;
@property(nonatomic, copy) PickerReply reply;
@property(nonatomic) BOOL wasActive;
@end

@implementation CascadeDisplay
- (void)finish:(int)status source:(SCContentFilter *)source {
    PickerReply reply = self.reply;
    if (!reply) return;
    self.reply = nil;
    SCContentSharingPicker *picker = SCContentSharingPicker.sharedPicker;
    [picker removeObserver:self];
    picker.defaultConfiguration = self.previous;
    picker.active = self.wasActive;
    self.previous = nil;
    self.source = source;
    if (status >= 0) reply(status);
}
- (void)contentSharingPicker:(SCContentSharingPicker *)picker didCancelForStream:(SCStream *)stream {
    if (!stream) dispatch_async(dispatch_get_main_queue(), ^{ [self finish:0 source:nil]; });
}
- (void)contentSharingPicker:(SCContentSharingPicker *)picker didUpdateWithFilter:(SCContentFilter *)filter forStream:(SCStream *)stream {
    if (!stream) dispatch_async(dispatch_get_main_queue(), ^{ [self finish:1 source:filter]; });
}
- (void)contentSharingPickerStartDidFailWithError:(NSError *)error {
    dispatch_async(dispatch_get_main_queue(), ^{ [self finish:2 source:nil]; });
}
@end

void *cascade_display_choose(PickerReply reply) {
    CascadeDisplay *owner = [CascadeDisplay new];
    SCContentSharingPicker *picker = SCContentSharingPicker.sharedPicker;
    owner.wasActive = picker.isActive;
    owner.previous = picker.defaultConfiguration;
    owner.reply = reply;
    SCContentSharingPickerConfiguration *config = [SCContentSharingPickerConfiguration new];
    config.allowedPickerModes = SCContentSharingPickerModeSingleDisplay | SCContentSharingPickerModeSingleWindow;
    config.allowsChangingSelectedContent = NO;
    picker.defaultConfiguration = config;
    [picker addObserver:owner];
    picker.active = YES;
    [picker present];
    return (__bridge_retained void *)owner;
}

void cascade_display_close(void *handle) {
    CascadeDisplay *owner = (__bridge_transfer CascadeDisplay *)handle;
    [owner finish:-1 source:nil];
    owner.source = nil;
}

static NSData *encodeStill(CGImageRef image) {
    NSMutableData *bytes = [NSMutableData data];
    CGImageDestinationRef dest = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)bytes, CFSTR("public.jpeg"), 1, NULL);
    if (!dest) return nil;
    NSDictionary *options = @{(__bridge NSString *)kCGImageDestinationLossyCompressionQuality: @0.82};
    CGImageDestinationAddImage(dest, image, (__bridge CFDictionaryRef)options);
    BOOL ok = CGImageDestinationFinalize(dest);
    CFRelease(dest);
    return ok ? bytes : nil;
}

void cascade_display_still(void *handle, FrameReply reply) {
    CascadeDisplay *owner = (__bridge CascadeDisplay *)handle;
    SCContentFilter *source = owner.source;
    CGSize size = source.contentRect.size;
    if (!source || size.width <= 0 || size.height <= 0) { reply(NULL, 0, 0, 0); return; }
    CGFloat scale = MIN(source.pointPixelScale, 1800.0 / MAX(size.width, size.height));
    SCStreamConfiguration *config = [SCStreamConfiguration new];
    config.width = MAX(1, (size_t)(size.width * scale));
    config.height = MAX(1, (size_t)(size.height * scale));
    config.showsCursor = YES;
    [SCScreenshotManager captureImageWithFilter:source configuration:config completionHandler:^(CGImageRef image, NSError *error) {
        if (!image || error || CGImageGetWidth(image) > 1800 || CGImageGetHeight(image) > 1800) {
            reply(NULL, 0, 0, 0);
            return;
        }
        CGImageRetain(image);
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            @autoreleasepool {
                NSData *data = encodeStill(image);
                reply(data.bytes, data.length, (uint32_t)CGImageGetWidth(image), (uint32_t)CGImageGetHeight(image));
                CGImageRelease(image);
            }
        });
    }];
}
