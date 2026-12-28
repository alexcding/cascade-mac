// This test never starts the system picker or requests screen access.
#import "../src/display.m"
#include <assert.h>
int main(void) {
    @autoreleasepool {
        CGColorSpaceRef color = CGColorSpaceCreateDeviceRGB();
        CGContextRef context = CGBitmapContextCreate(NULL,80,40,8,0,color,(CGBitmapInfo)kCGImageAlphaPremultipliedLast);
        CGColorSpaceRelease(color);
        assert(context);
        CGContextSetRGBFillColor(context,0.2,0.6,0.4,1);
        CGContextFillRect(context, CGRectMake(0,0,80,40));
        CGImageRef image = CGBitmapContextCreateImage(context);
        NSData *jpeg = encodeStill(image);
        CGImageRelease(image);
        CGContextRelease(context);
        CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)jpeg,NULL);
        assert(source && CFEqual(CGImageSourceGetType(source),CFSTR("public.jpeg")));
        CGImageRef decoded = CGImageSourceCreateImageAtIndex(source,0,NULL);
        assert(decoded && CGImageGetWidth(decoded)==80 && CGImageGetHeight(decoded)==40);
        CGImageRelease(decoded);
        CFRelease(source);
        CascadeDisplay *empty = [CascadeDisplay new];
        __block int count = 0;
        cascade_display_still((__bridge void *)empty, ^(const unsigned char *bytes,size_t len,uint32_t w,uint32_t h){
            assert(!bytes && !len && !w && !h);
            count++;
        });
        assert(count==1);
        puts("Screen still JPEG and missing source passed");
    }
}
