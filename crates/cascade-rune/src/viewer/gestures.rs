//! Keep at most one movement while waiting for the next picture. A tap
//! belongs to an exact picture. Movement may continue on the same document.
use super::*;

pub(super) struct Pending {
    at: (f64, f64),
    delta: Option<(f64, f64)>,
    zoom: Option<f64>,
    cursor: String,
}

impl Pending {
    pub(super) fn tap(&self) -> bool {
        self.delta.is_none() && self.zoom.is_none()
    }
    fn append(&mut self, at: (f64, f64), delta: Option<(f64, f64)>, zoom: Option<f64>) {
        self.at = at;
        if let Some((dx, dy)) = delta {
            let (x, y) = self.delta.unwrap_or_default();
            self.delta = Some(((x + dx).clamp(-4., 4.), (y + dy).clamp(-4., 4.)));
        }
        if let Some(by) = zoom {
            self.zoom = Some((self.zoom.unwrap_or(1.) * by).clamp(0.1, 10.));
        }
    }
}

impl Viewer {
    pub fn resize(&mut self, w: f32, h: f32) {
        self.canvas = (w, h);
        // Divide each dimension by the same ratio. Multiplying by
        // its rounded reciprocal can turn 2048 into 2047.999.
        let ratio = (w.max(h) / 2048.).max(1.);
        let size = if w / ratio >= 64. && h / ratio >= 64. {
            ((w / ratio) as u32, (h / ratio) as u32)
        } else {
            (0, 0)
        };
        if size != self.size {
            self.size = size;
            self.pointer = None;
            self.queued = None;
            if self.remote() {
                self.input = false;
                self.cursor.clear();
                self.due = 0.;
            }
        }
    }

    pub(super) fn queue(
        &mut self,
        point: (f64, f64),
        delta: Option<(f64, f64)>,
        zoom: Option<f64>,
    ) {
        let tap = delta.is_none() && zoom.is_none();
        if !tap
            && let Some(old) = self.queued.as_mut()
            && !old.tap()
        {
            old.append(point, delta, zoom);
            return;
        }
        let mut next = Pending {
            at: point,
            delta: None,
            zoom: None,
            cursor: self.cursor.clone(),
        };
        next.append(point, delta, zoom);
        self.queued = Some(next);
    }
    pub(super) fn advance(&mut self, data: &Value) {
        let document = field(data, "document");
        let cursor = field(data, "cursor");
        let tab = field(data, "tab");
        if data["acceptsInput"] != true
            || data["missedTap"] == true
            || tab != self.selected
            || document != self.document
            || self.queued.as_ref().is_some_and(|q| {
                q.cursor != cursor && (q.tap() || document.is_empty())
                    || q.zoom.is_some() && data["zooms"] != true
            })
        {
            self.queued = None;
        }
        self.document = document.to_string();
        self.selected = tab.to_owned();
        self.cursor = cursor.to_owned();
        self.input = data["acceptsInput"] == true && !tab.is_empty() && !cursor.is_empty();
        self.zooms = self.input && data["zooms"] == true;
    }
    pub(super) fn take_gesture(&mut self) -> Option<Value> {
        let mut next = self.queued.take()?;
        if !self.input || self.cursor.is_empty() || (next.tap() && next.cursor != self.cursor) {
            return None;
        }
        let mut input = json!({"x":next.at.0,"y":next.at.1});
        if let Some(scale) = next.zoom.take() {
            input["zoom"] = json!(scale)
        }
        if let Some((dx, dy)) = next.delta {
            let (x, y) = (dx.clamp(-2., 2.), dy.clamp(-2., 2.));
            if x != 0. {
                input["scrollX"] = json!(x);
            }
            // An explicit zero scroll is still not a click.
            if y != 0. || x == 0. {
                input["scroll"] = json!(y);
            }
            if x != dx || y != dy {
                next.delta = Some((dx - x, dy - y));
                self.queued = Some(next);
            }
        }
        Some(input)
    }
}

impl State {
    pub fn move_viewer(
        &mut self,
        point: (f32, f32),
        travel: Option<(f32, f32)>,
        zoom: Option<f64>,
        tx: &mut Tx,
    ) -> bool {
        let Some(v) = &mut self.viewer else {
            return false;
        };
        if !v.input
            || !self.visible
            || !self.focused
            || self.model.form.sheet != Sheet::Closed
            || (zoom.is_some() && !v.zooms)
            || v.control.is_some()
        {
            return false;
        }
        let (w, h) = v.canvas;
        let Some(pixels) = &v.pixels else {
            return false;
        };
        let (pw, ph) = pixels.size();
        let scale = (w / pw as f32).min(h / ph as f32);
        if scale <= 0. || !scale.is_finite() {
            return false;
        }
        v.point(point.0, point.1, w, h);
        let Some(position) = v.pointer else {
            return false;
        };
        let delta = travel.map(|(x, y)| {
            (
                -f64::from(x / (pw as f32 * scale)),
                -f64::from(y / (ph as f32 * scale)),
            )
        });
        if let Some((dx, dy)) = delta
            && (dx == 0. && dy == 0. || !dx.is_finite() || !dy.is_finite())
        {
            return true;
        }
        if zoom.is_some_and(|z| !z.is_finite() || z <= 0. || z == 1.) {
            return true;
        }
        if !v.remote() {
            if let Some((_, dy)) = delta {
                self.viewer_input(Some(dy), None, tx);
            }
            return true;
        }
        if v.selected.is_empty() || v.cursor.is_empty() {
            return false;
        }
        v.queue(position, delta, zoom);
        v.due = 0.;
        self.poll_viewer(tx);
        true
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn frame(cursor: &str) -> Value {
        json!({"cursor":cursor,"document":"document-1","tab":"page-a","acceptsInput":true,"zooms":true})
    }
    fn viewer() -> Viewer {
        let mut v = Viewer::new(Page::RemoteTask("mac".into(), "task".into()));
        v.resize(700., 500.);
        v.advance(&frame("first"));
        v
    }
    #[test]
    fn movements_accumulate_without_losing_a_scroll_or_emitting_a_tap_at_zero() {
        let mut v = viewer();
        for _ in 0..6 {
            v.queue((0.3, 0.4), Some((0.25, 0.5)), None);
        }
        v.queue((0.3, 0.4), None, Some(1.25));
        v.queue((0.3, 0.4), None, Some(1.2));
        v.advance(&frame("second"));
        let first = v.take_gesture().unwrap();
        assert_eq!(first["scroll"], 2.0);
        assert_eq!(first["scrollX"], 1.5);
        assert_eq!(first["zoom"], 1.5);
        let rest = v.take_gesture().unwrap();
        assert_eq!(rest["scroll"], 1.0);
        assert!(rest.get("zoom").is_none() && v.take_gesture().is_none());
        v.queue((0.2, 0.8), Some((0., 1.)), None);
        v.queue((0.2, 0.8), Some((0., -1.)), None);
        assert_eq!(v.take_gesture().unwrap()["scroll"], 0.);
    }
    #[test]
    fn input_never_follows_a_changed_tab_document_or_opt_out() {
        for (key, value) in [
            ("tab", json!("other")),
            ("document", json!("new")),
            ("acceptsInput", json!(false)),
            ("missedTap", json!(true)),
        ] {
            for delta in [Some((0.01, 0.1)), None] {
                let mut v = viewer();
                v.queue((0.25, 0.66), delta, None);
                let mut next = frame("first");
                next[key] = value.clone();
                v.advance(&next);
                assert!(v.take_gesture().is_none());
            }
        }
        let mut v = viewer();
        v.queue((0.3, 0.2), None, None);
        v.advance(&frame("second"));
        assert!(v.take_gesture().is_none());
        v.queue((0.3, 0.2), None, None);
        v.advance(&frame("second"));
        assert_eq!(v.take_gesture().unwrap(), json!({"x":0.3,"y":0.2}));
        v.queue((0.3, 0.2), None, None);
        v.resize(720., 520.);
        assert!(!v.input && v.cursor.is_empty() && v.take_gesture().is_none());
    }
    #[test]
    fn a_resize_replaces_an_outdated_reply_before_its_pixels_can_render() {
        let mut s = State::new();
        s.model.connected = true;
        s.focused = true;
        let mut v = viewer();
        s.model.page = v.page.clone();
        let (api, rx) = api::test_client();
        s.api = Some(api);
        let mut tx = Tx::default();
        v.pixels = Some(rune::Pixels::from_rgba(1, 1, vec![0, 0, 255, 255]));
        s.viewer = Some(v);
        s.poll_viewer(&mut tx);
        let Target::Frame(flight) = rx.try_recv().unwrap().target else {
            panic!()
        };
        s.viewer.as_mut().unwrap().resize(450., 330.);
        assert!(!s.frame_ready(flight, Err("old error".into()), &mut tx));
        let new = rx.try_recv().unwrap();
        assert_eq!(new.body["width"], 450);
        assert_eq!(new.body["height"], 330);
        assert!(new.body.get("cursor").is_none());
        assert!(s.viewer.as_ref().unwrap().error.is_empty());
    }
    #[test]
    fn motion_uses_fitted_picture_dimensions_and_ignores_outside_gestures() {
        let mut s = State::new();
        let mut v = viewer();
        v.pixels = Some(rune::Pixels::from_rgba(1, 1, vec![0, 0, 255, 255]));
        s.model.page = v.page.clone();
        s.viewer = Some(v);
        s.focused = true;
        s.model.connected = true;
        s.viewer.as_mut().unwrap().pending = Some(s.model.requests.serial.next());
        let mut tx = Tx::default();
        assert!(!s.move_viewer((20., 200.), Some((10., 10.)), None, &mut tx));
        assert!(s.move_viewer((350., 250.), Some((-250., 125.)), None, &mut tx));
        let gesture = s.viewer.as_mut().unwrap().take_gesture().unwrap();
        assert_eq!(
            gesture,
            json!({"x":0.5,"y":0.5,"scrollX":0.5,"scroll":-0.25})
        );
    }
}
