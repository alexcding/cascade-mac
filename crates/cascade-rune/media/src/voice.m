// Resolve the bundled WebRTC classes only for an explicitly started voice call.
// No framework lookup, microphone access or audio threads during ordinary app use.
#import <Foundation/Foundation.h>
#import <dlfcn.h>
typedef void (^PeerEvent)(int kind, const uint8_t *bytes, size_t size);

#if __has_include(<WebRTC/WebRTC.h>)
#import <WebRTC/WebRTC.h>

static BOOL loadRTC(void) {
    static dispatch_once_t once;
    static BOOL ready;
    dispatch_once(&once, ^{
        NSURL *path = [NSBundle.mainBundle.privateFrameworksURL URLByAppendingPathComponent:@"WebRTC.framework/WebRTC"];
        if (!path) return;
        void *handle = dlopen(path.fileSystemRepresentation, RTLD_LOCAL | RTLD_NOW);
        if (!handle) return;
        BOOL (*initialize)(void) = dlsym(handle, "RTCInitializeSSL");
        ready = initialize && initialize();
    });
    return ready;
}

@interface CascadeCall : NSObject <RTCDataChannelDelegate>
@property(nonatomic, strong) RTCPeerConnectionFactory *factory;
@property(nonatomic, strong) RTCPeerConnection *connection;
@property(nonatomic, strong) RTCAudioTrack *microphone;
@property(atomic) BOOL quiet;
@property(nonatomic, strong) RTCDataChannel *channel;
@property(nonatomic, copy) PeerEvent event;
@end

@implementation CascadeCall
- (void)emit:(int)kind data:(NSData *)data {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.event) self.event(kind, data.bytes, data.length);
    });
}
- (void)dataChannelDidChangeState:(RTCDataChannel *)channel {
    RTCDataChannelState state = channel.readyState;
    if (state == RTCDataChannelStateOpen) [self emit:1 data:nil];
    if (state == RTCDataChannelStateClosed) [self emit:2 data:nil];
}
- (void)dataChannel:(RTCDataChannel *)channel didReceiveMessageWithBuffer:(RTCDataBuffer *)buffer {
    if (!buffer.isBinary && buffer.data.length && buffer.data.length <= 65536)
        [self emit:3 data:buffer.data];
}
@end

static CascadeCall *openPeer(BOOL audio, PeerEvent event) {
    if (!loadRTC()) return nil;
    CascadeCall *call = [CascadeCall new];
    call.event = event;
    call.factory = [NSClassFromString(@"RTCPeerConnectionFactory") new];
    RTCConfiguration *config = [NSClassFromString(@"RTCConfiguration") new];
    config.sdpSemantics = RTCSdpSemanticsUnifiedPlan;
    RTCMediaConstraints *constraints = [[NSClassFromString(@"RTCMediaConstraints") alloc]
        initWithMandatoryConstraints:nil optionalConstraints:nil];
    call.connection = [call.factory peerConnectionWithConfiguration:config constraints:constraints delegate:nil];
    if (!call.connection) return nil;
    if (audio) {
        call.microphone = [call.factory audioTrackWithTrackId:@"microphone"];
        call.microphone.isEnabled = NO;
        if (!call.microphone || ![call.connection addTrack:call.microphone streamIds:@[@"voice"]]) return nil;
    }
    call.channel = [call.connection dataChannelForLabel:@"oai-events" configuration:[NSClassFromString(@"RTCDataChannelConfiguration") new]];
    if (!call.channel) return nil;
    call.channel.delegate = call;
    __weak CascadeCall *weak = call;
    [call.connection setLocalDescriptionWithCompletionHandler:^(NSError *error) {
        CascadeCall *current = weak;
        NSData *offer = error ? nil : [current.connection.localDescription.sdp dataUsingEncoding:NSUTF8StringEncoding];
        [current emit:offer.length ? 0 : 2 data:offer];
    }];
    return call;
}
void *cascade_peer_start(PeerEvent event) {
    return (__bridge_retained void *)openPeer(YES, event);
}
static void configureSound(CascadeCall *call) {
    for (RTCRtpReceiver *receiver in call.connection.receivers)
        if ([receiver.track.kind isEqualToString:@"audio"]) receiver.track.isEnabled = !call.quiet;
}
void cascade_peer_quiet(void *ptr, bool quiet) {
    CascadeCall *call = (__bridge CascadeCall *)ptr;
    call.quiet = quiet;
    configureSound(call);
}
void cascade_peer_answer(void *ptr, const char *sdp) {
    CascadeCall *call = (__bridge CascadeCall *)ptr;
    RTCSessionDescription *answer = [[NSClassFromString(@"RTCSessionDescription") alloc]
        initWithType:RTCSdpTypeAnswer sdp:[NSString stringWithUTF8String:sdp]];
    __weak CascadeCall *weak = call;
    [call.connection setRemoteDescription:answer completionHandler:^(NSError *error) {
        if (error) [weak emit:2 data:nil];
        else configureSound(weak);
    }];
}
void cascade_peer_mute(void *ptr, bool mute) {
    ((__bridge CascadeCall *)ptr).microphone.isEnabled = !mute;
}
bool cascade_peer_send(void *ptr, const uint8_t *bytes, size_t size) {
    CascadeCall *call = (__bridge CascadeCall *)ptr;
    RTCDataBuffer *buffer = [[NSClassFromString(@"RTCDataBuffer") alloc]
        initWithData:[NSData dataWithBytes:bytes length:size] isBinary:NO];
    return [call.channel sendData:buffer];
}
void cascade_peer_stop(void *ptr) {
    CascadeCall *call = (__bridge_transfer CascadeCall *)ptr;
    call.event = nil;
    call.microphone.isEnabled = NO;
    call.channel.delegate = nil;
    [call.channel close];
    [call.connection close];
}
#else
void *cascade_peer_start(PeerEvent event) { return NULL; }
void cascade_peer_answer(void *ptr, const char *sdp) {}
void cascade_peer_mute(void *ptr, bool mute) {}
void cascade_peer_quiet(void *ptr, bool quiet) {}
bool cascade_peer_send(void *ptr, const uint8_t *bytes, size_t size) { return false; }
void cascade_peer_stop(void *ptr) {}
#endif
