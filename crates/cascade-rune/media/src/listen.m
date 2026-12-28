#import <AVFoundation/AVFoundation.h>
#import <SoundAnalysis/SoundAnalysis.h>

// The tap forwards one channel without retaining AVAudioEngine's scratch buffer.
void *cascade_listener_start(void (^audio)(const float *, uint32_t, double)) {
    AVAudioEngine *engine = [AVAudioEngine new];
    AVAudioInputNode *input = engine.inputNode;
    AVAudioFormat *format = [input outputFormatForBus:0];
    if (!format.channelCount || format.sampleRate < 8000 || format.sampleRate > 192000 ||
        format.commonFormat != AVAudioPCMFormatFloat32 || format.interleaved)
        return NULL;
    [input installTapOnBus:0
                bufferSize:1024
                    format:nil
                     block:^(AVAudioPCMBuffer *buffer, AVAudioTime *time __attribute__((unused))) {
                       if (buffer.floatChannelData && !buffer.format.interleaved)
                           audio(buffer.floatChannelData[0], buffer.frameLength, buffer.format.sampleRate);
                     }];
    if (![engine startAndReturnError:NULL]) {
        [input removeTapOnBus:0];
        return NULL;
    }
    return (__bridge_retained void *)engine;
}
void cascade_listener_stop(void *ptr) {
    AVAudioEngine *engine = (__bridge_transfer AVAudioEngine *)ptr;
    [engine.inputNode removeTapOnBus:0];
    [engine stop];
}

@interface CascadeSpeech : NSObject <SNResultsObserving>
@property(atomic) double best;
@property(atomic) BOOL failed;
@end
@implementation CascadeSpeech
- (void)request:(id<SNRequest>)request didProduceResult:(id<SNResult>)result {
    if ([result isKindOfClass:SNClassificationResult.class]) {
        double score = [(SNClassificationResult *)result classificationForIdentifier:@"speech"].confidence;
        self.best = fmax(self.best, score);
    }
}
- (void)request:(id<SNRequest>)request didFailWithError:(NSError *)error {
    self.failed = YES;
}
@end

// Runs synchronously on the phrase worker. Never send unclassified audio.
int cascade_is_speech(const char *path) {
    @autoreleasepool {
        SNClassifySoundRequest *request =
            [[SNClassifySoundRequest alloc] initWithClassifierIdentifier:SNClassifierIdentifierVersion1
                                                                   error:NULL];
        request.windowDuration = CMTimeMake(1, 2);
        request.overlapFactor = 0.5;
        SNAudioFileAnalyzer *analyzer =
            [[SNAudioFileAnalyzer alloc] initWithURL:[NSURL fileURLWithPath:@(path)] error:NULL];
        CascadeSpeech *observer = [CascadeSpeech new];
        if (!request || ![analyzer addRequest:request withObserver:observer error:NULL])
            return -1;
        [analyzer analyze];
        return observer.failed ? -1 : observer.best >= 0.6;
    }
}
