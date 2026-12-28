// No microphone, Accessibility permission, UI events, windows or model calls.
#import "../src/control.m"
#import "../src/listen.m"
#include <assert.h>

int main(void) {
    @autoreleasepool {
        NSArray *save = @[@"AXButton", @"", @"Save", @"", @""];
        NSArray *secure = @[@"AXTextField", @"AXSecureTextField", @"", @"", @"Password"];
        NSArray *search = @[@"AXTextField", @"AXSearchField", @"", @"", @"Search"];
        assert(matches(save, @"save", false));
        assert(!matches(save, @"Save As", false));
        assert(!matches(save, @"Save", true));
        assert(!matches(secure, @"Password", true));
        assert(matches(search, @"Search", true));
        assert(!matches(search, @"Search", false));
        assert(!button(@"AXStaticText"));
        assert(button(@"AXLink"));

        NSString *name = [NSUUID.UUID.UUIDString stringByAppendingPathExtension:@"wav"];
        NSURL *url = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:name]];
        assert(cascade_is_speech(url.fileSystemRepresentation) == -1);
        @autoreleasepool {
            AVAudioFormat *format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:24000 channels:1];
            AVAudioFile *file = [[AVAudioFile alloc] initForWriting:url settings:format.settings error:NULL];
            AVAudioPCMBuffer *buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:48000];
            buffer.frameLength = 48000;
            memset(buffer.floatChannelData[0], 0, 48000 * sizeof(float));
            assert([file writeFromBuffer:buffer error:NULL]);
        }
        int result = cascade_is_speech(url.fileSystemRepresentation);
        [NSFileManager.defaultManager removeItemAtURL:url error:NULL];
        assert(result == 0);
        puts("Control roles, exact labels, secure fields, missing audio and silence passed.");
    }
}
