//! The address, navigation, bounds and zoom must still match the capture.
use super::*;
use std::sync::atomic::{AtomicU64, Ordering};

pub(super) fn next_document() -> u64 {
    static NEXT: AtomicU64 = AtomicU64::new(1);
    NEXT.fetch_add(1, Ordering::Relaxed)
}

#[derive(Clone, Debug, PartialEq)]
pub struct Document {
    pub id: u64,
    address: String,
    width: f64,
    height: f64,
    scale: f64,
    zoom: f64,
}

#[derive(Clone, Copy, Debug)]
pub struct Gesture {
    pub x: f64,
    pub y: f64,
    pub horizontal: Option<f64>,
    pub vertical: Option<f64>,
    pub zoom: Option<f64>,
}
impl Gesture {
    pub fn tap(&self) -> bool {
        self.horizontal.is_none() && self.vertical.is_none() && self.zoom.is_none()
    }
}

unsafe extern "C" {
    fn cascade_web_gesture(
        view: &WKWebView,
        x: f64,
        y: f64,
        tap: bool,
        dx: f64,
        dy: f64,
        zoom: f64,
    ) -> bool;
}

impl Page {
    pub fn document(&self) -> Option<Document> {
        let events = self.delegate.ivars();
        if events
            .pending
            .borrow()
            .iter()
            .any(|e| matches!(e, Event::Dialog(_) | Event::Closed))
        {
            return None;
        }
        let size = self.view.bounds().size;
        if size.width < 1. || size.height < 1. {
            return None;
        }
        // SAFETY: Page and the retained view are bound to WebKit's main thread.
        unsafe {
            if self.view.isLoading() {
                return None;
            }
            let url = self.view.URL().filter(|u| allowed(u, false))?;
            Some(Document {
                id: events.document.get(),
                address: url.absoluteString()?.to_string(),
                width: size.width,
                height: size.height,
                scale: self.view.magnification(),
                zoom: self.view.pageZoom(),
            })
        }
    }
    pub fn gesture(&self, seen: &Document, g: Gesture) -> bool {
        if self.document().as_ref() != Some(seen) {
            return false;
        }
        // SAFETY: the operation only borrows this web view during this call.
        // The adapter validates numeric bounds before using any coordinate.
        unsafe {
            cascade_web_gesture(
                &self.view,
                g.x,
                g.y,
                g.tap(),
                g.horizontal.unwrap_or(0.),
                g.vertical.unwrap_or(0.),
                g.zoom.unwrap_or(1.),
            )
        }
    }
}

impl Document {
    /// Resizing the window alone does not change the zoom's ownership.
    pub fn same_scale(&self, other: &Self) -> bool {
        self.id == other.id
            && self.address == other.address
            && self.scale == other.scale
            && self.zoom == other.zoom
    }
}
impl Page {
    /// Undo only magnification still attributable to a remote gesture.
    /// Leave independent local zoom, site settings and navigation alone.
    pub fn restore_remote_zoom(&self, original: &Document, expected: &Document) -> bool {
        if original.id != expected.id
            || original.address != expected.address
            || original.zoom != expected.zoom
            || original.scale == expected.scale
            || !self.document().is_some_and(|now| now.same_scale(expected))
        {
            return false;
        }
        // SAFETY: Page can only be used on WebKit's main thread and the
        // magnification came from this same document in this retained view.
        unsafe {
            self.view
                .setMagnification_centeredAtPoint(original.scale, self.view.bounds().origin);
        }
        true
    }
}
