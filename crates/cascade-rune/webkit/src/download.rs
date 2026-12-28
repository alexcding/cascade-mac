//! Downloads stay with their originating page. The page owns the transfer until
//! it completes or is cancelled. No payload is buffered by the Rune client.
use super::*;
use objc2::Message;
use objc2_foundation::{NSHTTPURLResponse, NSProgressReporting};
use std::path::{Path, PathBuf};

pub struct Download {
    pub id: u64,
    pub path: PathBuf,
    pub error: Option<String>,
    transfer: Option<Retained<WKDownload>>,
}
impl Download {
    pub fn running(&self) -> bool {
        self.transfer.is_some()
    }
    pub fn fraction(&self) -> Option<f64> {
        self.transfer
            .as_ref()
            .map(|d| d.progress().fractionCompleted().clamp(0., 1.))
    }
}
impl Drop for Download {
    fn drop(&mut self) {
        if let Some(active) = self.transfer.take() {
            release(&self.path);
            // SAFETY: WebKit transfer and delegate live on this main thread.
            unsafe {
                active.setDelegate(None);
                active.cancel(None);
            }
        }
    }
}

#[derive(Default)]
pub(super) struct Downloads {
    next: u64,
    pub items: Vec<Download>,
    #[cfg(feature = "login-test")]
    pub folder: Option<PathBuf>,
}
impl Downloads {
    fn folder(&self) -> Option<PathBuf> {
        #[cfg(feature = "login-test")]
        if let Some(path) = &self.folder {
            return Some(path.clone());
        }
        std::env::home_dir().map(|p| p.join("Downloads"))
    }
}

pub(super) fn response_policy(response: &WKNavigationResponse) -> WKNavigationResponsePolicy {
    // SAFETY: WebKit supplies the response during navigation.
    let (main, can_show, raw) = unsafe {
        (
            response.isForMainFrame(),
            response.canShowMIMEType(),
            response.response(),
        )
    };
    let attachment = raw
        .downcast_ref::<NSHTTPURLResponse>()
        .and_then(|r| r.valueForHTTPHeaderField(&NSString::from_str("Content-Disposition")))
        .is_some_and(|s| {
            s.to_string()
                .trim_start()
                .to_ascii_lowercase()
                .starts_with("attachment")
        });
    if attachment || (main && !can_show) {
        WKNavigationResponsePolicy::Download
    } else {
        WKNavigationResponsePolicy::Allow
    }
}

// WebKit refuses an existing destination. Reserve a distinct path across
// in-flight tabs on the main thread until WebKit creates the file.
thread_local! { static RESERVED:RefCell<std::collections::HashSet<PathBuf>>=RefCell::default(); }
fn destination(folder: &Path, suggested: &str) -> Option<PathBuf> {
    let file = Path::new(suggested)
        .file_name()
        .and_then(|s| s.to_str())
        .filter(|s| {
            !s.starts_with('.') && !s.contains([':', '\\']) && !s.chars().any(char::is_control)
        })
        .unwrap_or("Download");
    let (stem, ext) = file.rfind('.').map_or((file, ""), |at| file.split_at(at));
    for n in 1..=10_000 {
        let candidate = if n == 1 {
            folder.join(file)
        } else {
            folder.join(format!("{stem} {n}{ext}"))
        };
        match candidate.symlink_metadata() {
            Ok(_) => continue,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => (),
            Err(_) => return None,
        }
        if RESERVED.with(|paths| paths.borrow_mut().insert(candidate.clone())) {
            return Some(candidate);
        }
    }
    None
}
fn release(path: &Path) {
    let _ = RESERVED.try_with(|paths| paths.borrow_mut().remove(path));
}

impl Delegate {
    pub(super) fn track(&self, download: &WKDownload) {
        // SAFETY: this page retains its delegate and stops its downloads on drop.
        unsafe { download.setDelegate(Some(ProtocolObject::from_ref(self))) }
    }
    pub(super) fn begin(&self, download: &WKDownload, filename: &str) -> Option<Retained<NSURL>> {
        let mut downloads = self.ivars().downloads.borrow_mut();
        let path = destination(&downloads.folder()?, filename)?;
        let Some(url) = NSURL::from_file_path(&path) else {
            release(&path);
            return None;
        };
        downloads.next += 1;
        let id = downloads.next;
        downloads.items.push(Download {
            id,
            path,
            error: None,
            transfer: Some(download.retain()),
        });
        drop(downloads);
        self.ivars().send(Event::Changed);
        Some(url)
    }
    pub(super) fn finish(&self, download: &WKDownload, error: Option<String>) {
        let mut downloads = self.ivars().downloads.borrow_mut();
        if let Some(item) = downloads.items.iter_mut().find(|d| {
            d.transfer
                .as_deref()
                .is_some_and(|x| std::ptr::eq(x, download))
        }) {
            item.transfer = None;
            item.error = error;
            release(&item.path);
            drop(downloads);
            self.ivars().send(Event::Changed);
        }
    }
}
impl Page {
    pub fn downloads(&self) -> std::cell::Ref<'_, [Download]> {
        std::cell::Ref::map(self.delegate.ivars().downloads.borrow(), |d| {
            d.items.as_slice()
        })
    }
    pub fn dismiss_download(&self, id: u64) {
        let mut downloads = self.delegate.ivars().downloads.borrow_mut();
        if let Some(index) = downloads.items.iter().position(|d| d.id == id) {
            let item = downloads.items.remove(index);
            drop(downloads);
            drop(item);
            self.delegate.ivars().send(Event::Changed);
        }
    }
}
