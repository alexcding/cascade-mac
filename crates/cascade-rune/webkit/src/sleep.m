#import <WebKit/WebKit.h>

// An opt-in, read-only check in WebKit's isolated client world. No bridge into
// the app, no document contents returned. Any uncertainty leaves the tab alive.
static BOOL idle(WKWebView *view, NSURL *url) {
    return view && !view.loading && [view.URL isEqual:url]
        && view.cameraCaptureState == WKMediaCaptureStateNone
        && view.microphoneCaptureState == WKMediaCaptureStateNone
        && view.fullscreenState == WKFullscreenStateNotInFullscreen;
}

void cascade_web_prepare_sleep(WKWebView *view, void (^ready)(NSData *)) {
    NSURL *url = view.URL;
    if (!idle(view, url)) return;
    __weak WKWebView *weak = view;
    [view requestMediaPlaybackStateWithCompletionHandler:^(WKMediaPlaybackState state) {
        if (state != WKMediaPlaybackStateNone || !idle(weak,url)) return;
        NSString *test = @"document.readyState === 'complete' && document.designMode === 'off' && "
            @"!document.querySelector('input,textarea,select,[contenteditable],iframe,frame,audio,video,object,embed,canvas,dialog[open]') && "
            @"!document.fullscreenElement && !document.pictureInPictureElement";
        [weak evaluateJavaScript:test inFrame:nil inContentWorld:WKContentWorld.defaultClientWorld
             completionHandler:^(id result, NSError *error) {
            if (error || ![result isEqual:@YES] || !idle(weak,url)) return;
            [weak fetchDataOfTypes:WKWebViewDataTypeSessionStorage completionHandler:^(NSData *data, NSError *error) {
                if (error || !data || data.length > 4*1024*1024 || !idle(weak,url)) return;
                ready(data);
            }];
        }];
    }];
}

void cascade_web_restore_storage(WKWebView *view, NSData *storage) {
    [view restoreData:storage completionHandler:^(NSError *error) { (void)error; }];
}

// The desktop WebKit SPI used by BrowserPage is optional. Pair registration
// with removal in Page::drop only when this build of WebKit supports it.
bool cascade_web_observe_audio(WKWebView *view, NSObject *observer) {
    if (![view respondsToSelector:NSSelectorFromString(@"_isPlayingAudio")]) return false;
    [view addObserver:observer forKeyPath:@"_isPlayingAudio" options:0 context:NULL];
    return true;
}

bool cascade_web_playing_audio(WKWebView *view) {
    return [view respondsToSelector:NSSelectorFromString(@"_isPlayingAudio")]
        && [[view valueForKey:@"_isPlayingAudio"] boolValue];
}

void cascade_web_mute(WKWebView *view, bool muted) {
    SEL setter = NSSelectorFromString(@"_setPageMuted:");
    if ([view respondsToSelector:setter]) {
        IMP method = [view methodForSelector:setter];
        if (method) {
            ((void (*)(id, SEL, NSUInteger))method)(view, setter, muted ? 1 : 0);
            return;
        }
    }
    NSString *script = muted
        ? @"document.querySelectorAll('video,audio').forEach(m => { m.muted = true })"
        : @"document.querySelectorAll('video,audio').forEach(m => { m.muted = false })";
    [view evaluateJavaScript:script inFrame:nil inContentWorld:WKContentWorld.defaultClientWorld
           completionHandler:nil];
}
