//! Private WebKit store and run loop for the local popup test.
use super::*;
use objc2_app_kit::NSApplication;
use objc2_foundation::{NSDate, NSRunLoop};

pub struct Profile(Retained<WKWebsiteDataStore>, MainThreadMarker);

pub fn profile() -> Profile {
    let main = MainThreadMarker::new().expect("WebKit needs the main thread");
    NSApplication::sharedApplication(main);
    // SAFETY: the test creates a fresh, in-memory store on the main thread.
    Profile(
        unsafe { WKWebsiteDataStore::nonPersistentDataStore(main) },
        main,
    )
}

impl Profile {
    pub fn page(&self) -> Page {
        // SAFETY: only the local test page can open an automatic popup. A regular
        // window uses WebKit's normal user-gesture rules and its own store.
        let config = unsafe {
            let config = WKWebViewConfiguration::new(self.1);
            config.setWebsiteDataStore(&self.0);
            config
                .preferences()
                .setJavaScriptCanOpenWindowsAutomatically(true);
            config
        };
        Page::attach(self.1, &config, Rc::new(|| {})).expect("Rune native view")
    }

    pub fn step(&self) {
        NSRunLoop::mainRunLoop().runUntilDate(&NSDate::dateWithTimeIntervalSinceNow(0.01));
    }
}

pub fn download_folder(page: &Page, path: &std::path::Path) {
    page.delegate.ivars().downloads.borrow_mut().folder = Some(path.to_owned());
}

pub fn resize(page: &Page, width: f64, height: f64) {
    page.view
        .setFrameSize(objc2_foundation::NSSize::new(width, height));
}
