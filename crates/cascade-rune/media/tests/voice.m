#import "../src/voice.m"
#include <assert.h>

static void waitFor(BOOL (^ready)(void)) {
    NSDate *end = [NSDate dateWithTimeIntervalSinceNow:5];
    while (!ready() && end.timeIntervalSinceNow > 0)
        [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
    assert(ready());
}

int main(void) {
    @autoreleasepool {
        assert(!NSClassFromString(@"RTCPeerConnectionFactory"));
        __block NSString *offer;
        __block BOOL failed = NO;
        // No audio track, microphone permission, ICE server or external peer.
        CascadeCall *caller = openPeer(NO, ^(int event, const uint8_t *bytes, size_t size) {
            if (!event) offer = [[NSString alloc] initWithBytes:bytes length:size encoding:NSUTF8StringEncoding];
            if (event == 2) failed = YES;
        });
        assert(caller && !caller.microphone);
        waitFor(^BOOL{ return offer != nil || failed; });
        assert(!failed && [offer hasPrefix:@"v=0"] && [offer containsString:@"m=application"]);
        assert(![offer containsString:@"m=audio"]);
        assert([caller.channel.label isEqual:@"oai-events"]);
        void *peer = (__bridge_retained void *)caller;
        cascade_peer_mute(peer, true);
        cascade_peer_quiet(peer, true);
        assert(caller.quiet && !caller.microphone);
        cascade_peer_quiet(peer, false);
        assert(!caller.quiet && !caller.microphone);
        cascade_peer_answer(peer, "v=0\r\ninvalid");
        waitFor(^BOOL{ return failed; });
        cascade_peer_stop(peer);
        assert(!caller.event && !caller.channel.delegate);
        puts("On-demand WebRTC loading, local data offer, invalid answer and cleanup passed.");
    }
}
