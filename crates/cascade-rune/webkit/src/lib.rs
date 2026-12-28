//! Main-thread WebKit adapter. No message handlers or file privileges. Tab sleep uses an isolated readiness check.
use objc2::{
    DefinedClass, MainThreadOnly, define_class, msg_send,
    rc::Retained,
    runtime::{AnyObject, ProtocolObject},
};
use objc2_app_kit::NSView;
use objc2_foundation::{
    MainThreadMarker, NSError, NSObject, NSObjectNSKeyValueObserverRegistration, NSObjectProtocol,
    NSRect, NSString, NSURL, NSURLRequest,
};
use objc2_web_kit::*;
use raw_window_handle::{HasWindowHandle, RawWindowHandle};
use std::{cell::RefCell, rc::Rc};

pub mod dialog;
pub mod download;
mod gesture;
pub use gesture::{Document, Gesture};
use dialog::{Answer, Kind};
use objc2_foundation::NSArray;
pub enum Edit {
    Delete,
    PastePlain,
}
pub enum Event {
    Dialog(dialog::Dialog),
    Navigating,
    Changed,
    Error(String),
    Popup(Box<Page>),
    ReadyToSleep(u64, Storage),
    Closed,
}

type Notify = Rc<dyn Fn()>;
struct Events {
    document:std::cell::Cell<u64>,
    downloads: RefCell<download::Downloads>,
    pending: RefCell<Vec<Event>>,
    notify: Notify,
}
impl Events {
    fn send(&self, event: Event) {
        if matches!(event, Event::Navigating | Event::Dialog(_) | Event::Closed | Event::Error(_)) {
            self.document.set(gesture::next_document());
        }
        let mut queue = self.pending.borrow_mut();
        if matches!(event, Event::Changed) && matches!(queue.last(), Some(Event::Changed)) {
            return;
        }
        let wake = queue.is_empty();
        queue.push(event);
        drop(queue);
        if wake {
            (self.notify)()
        }
    }
    fn failed(&self, error: &NSError) {
        if error.code() != -999 && !(error.code() == 102 && error.domain().to_string()=="WebKitErrorDomain") {
            // NSURLErrorCancelled when replaced by another request
            self.send(Event::Error(error.localizedDescription().to_string()));
        }
    }
}

fn allowed(url: &NSURL, child: bool) -> bool {
    let scheme = url
        .scheme()
        .map(|s| s.to_string())
        .unwrap_or_default()
        .to_ascii_lowercase();
    match scheme.as_str() {
        "https" | "http" => {
            url.host().is_some() && url.user().is_none() && url.password().is_none()
        }
        "about" => {
            child
                || url
                    .absoluteString()
                    .is_some_and(|s| s.to_string() == "about:blank")
        }
        "blob" | "data" => child,
        _ => false,
    }
}

// SAFETY: NSObject permits subclassing. These selectors follow the generated
// protocol signatures. All callbacks and retained UI objects stay on the main thread.
define_class!(
    #[unsafe(super = NSObject)]
    #[name = "CascadeRuneWebDelegate"]
    #[thread_kind = MainThreadOnly]
    #[ivars = Events]
    struct Delegate;
    unsafe impl NSObjectProtocol for Delegate {}
    impl Delegate {
        #[unsafe(method(observeValueForKeyPath:ofObject:change:context:))]
        fn observe(&self, _: &NSString, _: &AnyObject, _: &AnyObject, _: *mut std::ffi::c_void) {
            self.ivars().send(Event::Changed);
        }
    }
    unsafe impl WKNavigationDelegate for Delegate {
        #[unsafe(method(webView:decidePolicyForNavigationAction:decisionHandler:))]
        fn decide(&self, _: &WKWebView, action:&WKNavigationAction,
            reply:&block2::DynBlock<dyn Fn(WKNavigationActionPolicy)>) {
            // SAFETY: WebKit supplies the frame and one-shot decision block.
            let policy = unsafe {
                let child = action.targetFrame().is_some_and(|frame| !frame.isMainFrame());
                match action.request().URL() {
                    Some(u) if action.shouldPerformDownload() && (allowed(&u,false) ||
                        u.scheme().is_some_and(|s|matches!(s.to_string().as_str(),"blob"|"data"))) => WKNavigationActionPolicy::Download,
                    Some(u) if allowed(&u,child) => WKNavigationActionPolicy::Allow,
                    _ => WKNavigationActionPolicy::Cancel,
                }
            };
            reply.call((policy,));
        }
        #[unsafe(method(webView:decidePolicyForNavigationResponse:decisionHandler:))]
        fn response(&self,_:&WKWebView,response:&WKNavigationResponse,reply:&block2::DynBlock<dyn Fn(WKNavigationResponsePolicy)>) {
            reply.call((download::response_policy(response),));
        }
        #[unsafe(method(webView:navigationAction:didBecomeDownload:))]
        fn action_download(&self,_:&WKWebView,_:&WKNavigationAction,download:&WKDownload) { self.track(download); }
        #[unsafe(method(webView:navigationResponse:didBecomeDownload:))]
        fn response_download(&self,_:&WKWebView,_:&WKNavigationResponse,download:&WKDownload) { self.track(download); }
        #[unsafe(method(webView:didStartProvisionalNavigation:))]
        fn began(&self,_:&WKWebView,_:Option<&WKNavigation>){ self.ivars().send(Event::Navigating); }
        #[unsafe(method(webView:didFailProvisionalNavigation:withError:))]
        fn failed(&self, _: &WKWebView, _:Option<&WKNavigation>, e:&NSError) { self.ivars().failed(e) }
        #[unsafe(method(webView:didFailNavigation:withError:))]
        fn interrupted(&self, _: &WKWebView, _:Option<&WKNavigation>, e:&NSError) { self.ivars().failed(e) }
        #[unsafe(method(webViewWebContentProcessDidTerminate:))]
        fn terminated(&self,_:&WKWebView) {
            self.ivars().send(Event::Error("Page stopped responding. Reload to try again.".into()));
        }
    }
    unsafe impl WKDownloadDelegate for Delegate {
        #[unsafe(method(download:decideDestinationUsingResponse:suggestedFilename:completionHandler:))]
        fn destination(&self,download:&WKDownload,_:&objc2_foundation::NSURLResponse,name:&NSString,reply:&block2::DynBlock<dyn Fn(*mut NSURL)>) {
            let url=self.begin(download,&name.to_string());
            if url.is_none(){self.ivars().send(Event::Error("Could not save to Downloads.".into()));}
            reply.call((url.as_ref().map_or(std::ptr::null_mut(),|u|Retained::as_ptr(u).cast_mut()),));
        }
        #[unsafe(method(downloadDidFinish:))]
        fn finished(&self,download:&WKDownload){self.finish(download,None)}
        #[unsafe(method(download:didFailWithError:resumeData:))]
        fn failed_download(&self,download:&WKDownload,error:&NSError,_:Option<&objc2_foundation::NSData>){
            self.finish(download,Some(error.localizedDescription().to_string()));
        }
    }
    unsafe impl WKUIDelegate for Delegate {
        #[unsafe(method(webView:runJavaScriptAlertPanelWithMessage:initiatedByFrame:completionHandler:))]
        fn alert(&self, _: &WKWebView, message: &NSString, frame: &WKFrameInfo, reply: &block2::DynBlock<dyn Fn()>) {
            let reply = reply.copy();
            self.dialog(frame, &message.to_string(), Kind::Alert, move |_| reply.call(()));
        }
        #[unsafe(method(webView:runJavaScriptConfirmPanelWithMessage:initiatedByFrame:completionHandler:))]
        fn confirm(&self, _: &WKWebView, message: &NSString, frame: &WKFrameInfo, reply: &block2::DynBlock<dyn Fn(objc2::runtime::Bool)>) {
            let reply = reply.copy();
            self.dialog(frame, &message.to_string(), Kind::Confirm, move |answer| {
                reply.call((objc2::runtime::Bool::new(matches!(answer, Answer::Accept(_))),));
            });
        }
        #[unsafe(method(webView:runJavaScriptTextInputPanelWithPrompt:defaultText:initiatedByFrame:completionHandler:))]
        fn prompt(&self, _: &WKWebView, message: &NSString, initial: Option<&NSString>, frame: &WKFrameInfo, reply: &block2::DynBlock<dyn Fn(*mut NSString)>) {
            let reply = reply.copy();
            let initial = initial.map(ToString::to_string).unwrap_or_default();
            self.dialog(frame, &message.to_string(), Kind::Prompt(initial), move |answer| {
                let text = match answer { Answer::Accept(text) => Some(NSString::from_str(&text)), _ => None };
                reply.call((text.as_ref().map_or(std::ptr::null_mut(), |s| Retained::as_ptr(s).cast_mut()),));
            });
        }
        #[unsafe(method(webView:runOpenPanelWithParameters:initiatedByFrame:completionHandler:))]
        fn files(&self, _: &WKWebView, params: &WKOpenPanelParameters, frame: &WKFrameInfo, reply: &block2::DynBlock<dyn Fn(*mut NSArray<NSURL>)>) {
            let reply = reply.copy();
            // SAFETY: the delegate receives the active request's immutable picker parameters.
            let kind = unsafe { Kind::Files { multiple:params.allowsMultipleSelection(), directories:params.allowsDirectories() } };
            self.dialog(frame, "Choose files to share with this site.", kind, move |answer| {
                let urls = match answer {
                    Answer::Files(paths) => paths.iter().map(|path| path.to_str().map(|s| NSURL::fileURLWithPath(&NSString::from_str(s)))).collect::<Option<Vec<_>>>()
                        .map(|urls| NSArray::from_retained_slice(&urls)),
                    _ => None,
                };
                reply.call((urls.as_ref().map_or(std::ptr::null_mut(), |s| Retained::as_ptr(s).cast_mut()),));
            });
        }
        #[unsafe(method_id(webView:createWebViewWithConfiguration:forNavigationAction:windowFeatures:))]
        fn popup(&self, _: &WKWebView, config:&WKWebViewConfiguration, action: &WKNavigationAction, _: &WKWindowFeatures) -> Option<Retained<WKWebView>> {
            // SAFETY: only a new window on an allowed top-level URL may create a tab.
            if unsafe { action.targetFrame().is_some() || !action.request().URL().is_some_and(|url| allowed(&url, false)) } {
                None
            } else {
            // Preserve WebKit's supplied configuration and opener for login flows.
            Page::attach(self.mtm(),config,self.ivars().notify.clone()).map(|page| {
            let view=page.view.clone();
            self.ivars().send(Event::Popup(Box::new(page)));
            view })
            }
        }
        #[unsafe(method(webViewDidClose:))]
        fn closed(&self, _: &WKWebView) { self.ivars().send(Event::Closed) }
    }
);

pub struct Page {
    pub slot: rune::NativeView,
    view: Retained<WKWebView>,
    delegate: Retained<Delegate>,
    observing_audio: bool,
}

const KEYS: &[&str] = &["URL", "title", "loading", "canGoBack", "canGoForward"];
impl Page {
    pub fn new(extensions:&Extensions,notify: Notify) -> Option<Self> {
        let mtm = MainThreadMarker::new()?;
        // SAFETY: persistent, app-scoped store, shared across this app's tabs.
        let config = unsafe {
            let config = WKWebViewConfiguration::new(mtm);
            cascade_extensions_attach(&extensions.0,&config);
            config.setWebsiteDataStore(&WKWebsiteDataStore::defaultDataStore(mtm));
            config
        };
        Self::attach(mtm, &config, notify)
    }
    fn attach(
        mtm: MainThreadMarker,
        config: &WKWebViewConfiguration,
        notify: Notify,
    ) -> Option<Self> {
        let slot = rune::NativeView::new();
        let RawWindowHandle::AppKit(handle) = slot.window_handle().ok()?.as_raw() else {
            return None;
        };
        let obj = Delegate::alloc(mtm).set_ivars(Events {
            document: std::cell::Cell::new(gesture::next_document()),
            downloads: Default::default(),
            pending: Default::default(),
            notify,
        });
        // SAFETY: Rune owns the NSView until slot is dropped. It sizes the
        // subview. Keep both weak delegates and the KVO observer alive until Drop.
        unsafe {
            let host = &*handle.ns_view.cast::<NSView>().as_ptr();
            let delegate: Retained<Delegate> = msg_send![super(obj), init];
            let view =
                WKWebView::initWithFrame_configuration(WKWebView::alloc(mtm), NSRect::ZERO, config);
            view.setNavigationDelegate(Some(ProtocolObject::from_ref(&*delegate)));
            view.setUIDelegate(Some(ProtocolObject::from_ref(&*delegate)));
            view.setAllowsBackForwardNavigationGestures(true);
            for key in KEYS {
                view.addObserver_forKeyPath_options_context(
                    &delegate,
                    &NSString::from_str(key),
                    objc2_foundation::NSKeyValueObservingOptions::empty(),
                    std::ptr::null_mut(),
                );
            }
            host.addSubview(&view);
            Some(Self {
                slot,
                observing_audio: cascade_web_observe_audio(&view, &delegate),
                view,
                delegate,
            })
        }
    }
    pub fn events(&self) -> Vec<Event> {
        self.delegate.ivars().pending.take()
    }
    pub fn load(&self, address: &str) -> bool {
        let Some(url) =
            NSURL::URLWithString(&NSString::from_str(address)).filter(|u| allowed(u, false))
        else {
            return false;
        };
        // SAFETY: the retained view and request are valid for this synchronous call.
        unsafe {
            self.view
                .loadRequest(&NSURLRequest::requestWithURL(&url))
                .is_some()
        }
    }
    pub fn playing_audio(&self) -> bool {
        // SAFETY: the main-thread view is retained for the duration of the call.
        self.observing_audio && unsafe { cascade_web_playing_audio(&self.view) }
    }
    pub fn mute(&self, muted: bool) {
        // SAFETY: the main-thread view is retained for the duration of the call.
        unsafe { cascade_web_mute(&self.view, muted) }
    }
    pub fn status(&self) -> (String, String, bool, bool, bool) {
        // SAFETY: read public WKWebView properties on its owning thread.
        unsafe {
            (
                self.view
                    .URL()
                    .and_then(|url| url.absoluteString())
                    .map(|x| x.to_string())
                    .unwrap_or_default(),
                self.view.title().map(|x| x.to_string()).unwrap_or_default(),
                self.view.canGoBack(),
                self.view.canGoForward(),
                self.view.isLoading(),
            )
        }
    }
    // SAFETY: these operations use the retained main-thread web view without
    // borrowing WebKit objects beyond each call.
    pub fn back(&self) {
        unsafe {
            self.view.goBack();
        }
    }
    pub fn forward(&self) {
        unsafe {
            self.view.goForward();
        }
    }
    pub fn reload(&self) {
        unsafe {
            self.view.reload();
        }
    }
    pub fn stop(&self) {
        unsafe {
            self.view.stopLoading();
        }
    }
    pub fn focused(&self) -> bool {
        self.view.window().and_then(|w| w.firstResponder())
            .and_then(|r| r.downcast::<NSView>().ok())
            .is_some_and(|v| v.isDescendantOf(&self.view))
    }
    /// Use the focused web content's editing commands, including cross-origin
    /// inputs. No script or clipboard contents cross into Cascade.
    pub fn edit(&self, action: Edit) {
        let Some(responder) = self.view.window().and_then(|w| w.firstResponder())
            .and_then(|r| r.downcast::<NSView>().ok())
            .filter(|v| v.isDescendantOf(&self.view)) else { return };
        let selector = match action {
            Edit::Delete => objc2::sel!(delete:),
            Edit::PastePlain => objc2::sel!(pasteAsPlainText:),
        };
        // SAFETY: both are standard single-sender responder actions.
        unsafe { responder.tryToPerform_with(selector, None); }
    }
    pub fn zoom(&self, scale: f64) {
        unsafe {
            self.view.setPageZoom(scale);
        }
    }
    pub fn find(&self, text: &str, backwards: bool) {
        // SAFETY: the block captures nothing and WebKit copies it for async use.
        unsafe {
            let config = WKFindConfiguration::new(self.view.mtm());
            config.setBackwards(backwards);
            config.setWraps(true);
            self.view.findString_withConfiguration_completionHandler(
                &NSString::from_str(text),
                Some(&config),
                &block2::StackBlock::new(|_| {}),
            );
        }
    }
}
impl Drop for Page {
    fn drop(&mut self) {
        // SAFETY: registration is paired exactly once with attach, before releasing the delegate.
        unsafe {
            for key in KEYS {
                self.view
                    .removeObserver_forKeyPath(&self.delegate, &NSString::from_str(key));
            }
            if self.observing_audio {
                self.view.removeObserver_forKeyPath(&self.delegate, &NSString::from_str("_isPlayingAudio"));
            }
            self.view.setNavigationDelegate(None);
            self.view.setUIDelegate(None);
            self.view.stopLoading();
            self.view.removeFromSuperview();
        }
    }
}

/// Opaque, in-memory WebKit back/forward list. Only pass it to the same engine.
pub struct Storage(Retained<AnyObject>);
pub struct History(Retained<AnyObject>, Option<Storage>);
unsafe extern "C" {
    fn cascade_web_observe_audio(view: &WKWebView, observer: &NSObject) -> bool;
    fn cascade_web_playing_audio(view: &WKWebView) -> bool;
    fn cascade_web_mute(view: &WKWebView, muted: bool);
    fn cascade_web_prepare_sleep(view:&WKWebView, ready:&block2::DynBlock<dyn Fn(*mut AnyObject)>);
    fn cascade_web_restore_storage(view:&WKWebView, storage:&AnyObject);
}
impl Page {
    pub fn prepare_sleep(&self, token:u64){
        let delegate=self.delegate.clone();
        let ready=block2::RcBlock::new(move|data:*mut AnyObject|{
            // SAFETY: the block receives a live NSData on the WebKit main thread.
            if let Some(data)=unsafe{Retained::retain(data)}{
                delegate.ivars().send(Event::ReadyToSleep(token, Storage(data)))
            }
        });
        // SAFETY: WebKit retains each callback for the duration of the async operation.
        unsafe{cascade_web_prepare_sleep(&self.view,&ready)}
    }
}
impl History {
    pub fn with_storage(mut self, storage:Storage)->Self{
        self.1=Some(storage);
        self
    }
}
impl Page {
    pub fn history(&self) -> Option<History> {
        // SAFETY: this does not expose or serialize WebKit's private state.
        unsafe { self.view.interactionState().map(|state|History(state,None)) }
    }
    pub fn restore(&self, history: History) -> bool {
        // SAFETY: History can only be constructed by the matching getter.
        unsafe {
            if let Some(storage)=history.1 {
                cascade_web_restore_storage(&self.view,&storage.0);
            }
            self.view.setInteractionState(Some(&history.0));
            self.view.backForwardList().currentItem().is_some()
        }
    }
}

/// Remove this application's website data. Never access a system browser's store.
pub fn clear_data(done: impl Fn() + 'static) {
    let Some(mtm) = MainThreadMarker::new() else {
        return;
    };
    // SAFETY: WebKit copies the completion block until the operation finishes.
    unsafe {
        WKWebsiteDataStore::defaultDataStore(mtm)
            .removeDataOfTypes_modifiedSince_completionHandler(
                &WKWebsiteDataStore::allWebsiteDataTypes(mtm),
                &objc2_foundation::NSDate::distantPast(),
                &block2::RcBlock::new(done),
            );
    }
}

impl Page {
    /// Capture this tab only. The callback can run on the encoder queue.
    pub fn capture<F: FnOnce(Option<&[u8]>) + Send + 'static>(&self, w: u32, h: u32, previous: Option<&str>, done: F) {
        use std::ffi::c_void;
        unsafe extern "C" {
            fn cascade_capture(
                page: *const WKWebView,
                w: u32,
                h: u32,
                previous: *const NSString,
                opaque: *mut c_void,
                callback: unsafe extern "C" fn(*mut c_void, *const u8, usize),
            );
        }
        unsafe extern "C" fn complete<F: FnOnce(Option<&[u8]>)>(
            opaque: *mut c_void,
            p: *const u8,
            n: usize,
        ) {
            // SAFETY: the adapter calls back exactly once, with data retained for this scope.
            let callback = unsafe { Box::from_raw(opaque.cast::<F>()) };
            let data = if p.is_null() {
                None
            } else {
                Some(unsafe { std::slice::from_raw_parts(p, n) })
            };
            callback(data);
        }
        let previous = previous.map(NSString::from_str);
        // SAFETY: WKWebView is main-thread bound. The asynchronous block retains
        // the optional immutable comparison key until the encoder is finished.
        unsafe {
            cascade_capture(
                &*self.view,
                w,
                h,
                previous.as_ref().map_or(std::ptr::null(), Retained::as_ptr),
                Box::into_raw(Box::new(done)).cast(),
                complete::<F>,
            )
        }
    }
}

/// WebKit extension state belongs to the same main thread as the pages.
pub struct Extensions(Retained<AnyObject>);
unsafe extern "C" {
    fn cascade_extensions_new()->*mut AnyObject;
    fn cascade_extensions_attach(host:&AnyObject,config:&WKWebViewConfiguration);
    fn cascade_extensions_set(host:&AnyObject,enable:i32,done:&block2::DynBlock<dyn Fn(i32)>);
}
impl Extensions{
    pub fn new()->Option<Self>{
        MainThreadMarker::new()?;
        // SAFETY: the bridge returns a retained object, transferred to this owner.
        unsafe{Retained::from_raw(cascade_extensions_new()).map(Self)}
    }
    pub fn set(&self, enable:bool,done:impl Fn(Result<(),&'static str>)+'static){
        let block=block2::RcBlock::new(move |status:i32|done(match status{
            0=>Ok(()),
            1=>Err("Install uBlock Origin Lite from the Mac App Store, then try again."),
            2=>Err("Could not verify the App Store signature for uBlock Origin Lite."),
            4=>Err("WebKit could not unload the extension. Quit and reopen Cascade."),
            _=>Err("WebKit could not load the uBlock Origin Lite Safari extension."),
        }));
        // SAFETY: the host retains the block until its single main-thread callback.
        unsafe{cascade_extensions_set(&self.0,i32::from(enable),&block)}
    }
}

#[cfg(feature = "login-test")]
pub mod fixture;
