#import <AppKit/NSApplication.h>
#import "../src/updater.m"
#include <assert.h>

int main(void) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        NSURL *bundle = NSBundle.mainBundle.bundleURL;
        NSMutableDictionary *info = [NSBundle.mainBundle.infoDictionary mutableCopy];
        assert(configured(info, bundle));
        assert(!configured(info, [bundle URLByAppendingPathComponent:@"Empty.app"]));
        NSString *valid = info[@"SUFeedURL"];
        for (NSString *url in @[@"", @"http://example.org/feed", @"file:///tmp/feed",
             @"https://me@example.org/feed", @"https://example.org/#fragment", @"https://"]) {
            info[@"SUFeedURL"] = url;
            assert(!configured(info, bundle));
        }
        info[@"SUFeedURL"] = valid;
        for (NSString *key in @[@"", @"invalid", [[NSMutableData dataWithLength:31] base64EncodedStringWithOptions:0],
             [[NSMutableData dataWithLength:33] base64EncodedStringWithOptions:0]]) {
            info[@"SUPublicEDKey"] = key;
            assert(!configured(info, bundle));
        }
        __block BOOL available = NO;
        cascade_updates_start(^(int enabled) { available = enabled; });
        assert(updates && !updates.controller.updater.automaticallyChecksForUpdates);
        NSDate *end = [NSDate dateWithTimeIntervalSinceNow:3];
        while (!available && end.timeIntervalSinceNow > 0) {
            [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
        }
        assert(available);
        puts("Sparkle configuration, startup and menu availability passed.");
    }
}
