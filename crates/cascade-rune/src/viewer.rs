//! Visible-only simulator and paired browser. A response owns its decoder and
//! stream identity until delivery, including when the pane closed mid-frame.
use super::*;
use rune::machine::Attempt;
mod gestures;
mod tabs;
#[cfg(target_os = "macos")]
pub mod video;
#[cfg(target_os = "macos")]
type Decoder = std::sync::Arc<std::sync::Mutex<cascade_media::Decoder>>;
#[cfg(not(target_os = "macos"))]
type Decoder = ();
#[derive(Clone, Debug, PartialEq)]
pub enum Control {
    Toggle,
    Select(String),
    Refresh,
    Home,
    Zoom(f64),
    Type,
}
#[derive(Clone, Copy, Debug, PartialEq)]
enum Kind {
    List,
    Boot,
    Input,
    Shot,
    Remote,
}
pub struct Flight {
    id: Attempt,
    kind: Kind,
    size: (u32, u32),
    decoder: Decoder,
    close: Option<(String, Value)>,
}
pub struct Frame {
    metadata: Value,
    #[cfg(target_os = "macos")]
    image: Option<cascade_media::Frame>,
}
impl Flight {
    pub fn decode(&self, mut v: Value) -> Result<Frame, String> {
        #[cfg(target_os = "macos")]
        {
            use base64::{Engine, engine::general_purpose::STANDARD};
            fn bytes(v: Value, limit: usize) -> Result<Vec<u8>, String> {
                let raw = v
                    .as_str()
                    .filter(|x| x.len() <= limit.div_ceil(3) * 4)
                    .ok_or("Invalid frame size.")?;
                STANDARD
                    .decode(raw)
                    .map_err(|_| "Invalid image data.".into())
            }
            let image = match self.kind {
                Kind::Shot => Some(
                    cascade_media::png(&bytes(v["bytesBase64"].take(), 24 << 20)?)
                        .ok_or("Invalid simulator image.")?,
                ),
                Kind::Remote if v["unchanged"] != true => {
                    let p = v["parameters"].take();
                    if !(3..=8).contains(&list(&p).len()) {
                        return Err("Missing video parameters.".into());
                    }
                    let params = list(&p)
                        .iter()
                        .map(|x| bytes(x.clone(), 65535))
                        .collect::<Result<Vec<_>, _>>()?;
                    let packet = bytes(v["packet"].take(), 4 << 20)?;
                    Some(
                        self.decoder
                            .lock()
                            .map_err(|_| "Decoder stopped.")?
                            .decode(params, &packet)
                            .ok_or("Could not decode the paired Mac’s screen.")?,
                    )
                }
                _ => None,
            };
            Ok(Frame { metadata: v, image })
        }
        #[cfg(not(target_os = "macos"))]
        {
            Err("Video decoding is unavailable on this platform.".into())
        }
    }
}
pub struct Viewer {
    page: Page,
    stream: String,
    decoder: Decoder,
    pending: Option<Attempt>,
    due: f64,
    pub size: (u32, u32),
    pub text: TextEdit,
    pub pixels: Option<rune::Pixels>,
    pub error: String,
    pub fallback: bool,
    #[cfg(target_os = "macos")]
    live: Option<(Attempt, cascade_backend::ffi::VideoGuard)>,
    pub items: Vec<Value>,
    pub selected: String,
    /// The device an agent drove, picked once the list names it.
    wanted: Option<String>,
    pub input: bool,
    pub zooms: bool,
    cursor: String,
    pointer: Option<(f64, f64)>,
    queued: Option<gestures::Pending>,
    canvas: (f32, f32),
    document: String,
    control: Option<Control>,
}
impl Viewer {
    fn new(page: Page) -> Self {
        Self {
            page,
            stream: uuid::Uuid::new_v4().to_string(),
            decoder: Default::default(),
            pending: None,
            due: 0.,
            size: (0, 0),
            text: TextEdit::default(),
            pixels: None,
            error: String::new(),
            fallback: false,
            #[cfg(target_os = "macos")]
            live: None,
            items: vec![],
            selected: String::new(),
            wanted: None,
            input: false,
            zooms: false,
            cursor: String::new(),
            pointer: None,
            queued: None,
            canvas: (0., 0.),
            document: String::new(),
            control: None,
        }
    }
    fn pause_video(&mut self) {
        #[cfg(target_os = "macos")]
        if self.live.take().is_some() {
            self.input = false;
            self.pointer = None;
        }
    }
    pub fn remote(&self) -> bool {
        matches!(self.page, Page::RemoteTask(..))
    }
    pub fn id<'a>(&self, v: &'a Value) -> &'a str {
        field(v, if self.remote() { "id" } else { "udid" })
    }
    pub fn title(&self, v: &Value) -> String {
        if self.remote() {
            let name = field(v, "title").trim();
            if name.is_empty() {
                "Untitled".into()
            } else {
                name.into()
            }
        } else {
            format!("{} · {}", field(v, "name"), field(v, "runtime"))
        }
    }
    fn selected_item(&self) -> Option<&Value> {
        self.items.iter().find(|v| self.id(v) == self.selected)
    }
    fn close(&self) -> Option<(String, Value)> {
        let Page::RemoteTask(peer, id) = &self.page else {
            return None;
        };
        Some((
            format!("/api/remote/peers/{peer}/session-browser"),
            json!({"task":id,"stream":self.stream,"width":self.size.0,"height":self.size.1,"close":true}),
        ))
    }
    pub fn point(&mut self, x: f32, y: f32, w: f32, h: f32) {
        self.pointer = self.pixels.as_ref().and_then(|p| {
            let (a, b) = p.size();
            let scale = (w / a as f32).min(h / b as f32);
            let x = (x - w / 2.) / (a as f32 * scale) + 0.5;
            let y = (y - h / 2.) / (b as f32 * scale) + 0.5;
            ((0.0..1.).contains(&x) && (0.0..1.).contains(&y)).then_some((x.into(), y.into()))
        })
    }
}
impl State {
    fn end_stream(&mut self, close: Option<(String, Value)>) {
        if let Some((path, body)) = close {
            self.issue(api::Request {
                target: Target::Hook,
                method: "POST",
                path,
                body,
            });
        }
    }
    pub fn show_simulator(&mut self, device: Value) {
        if self.viewer.is_some()
            || self.model.form.sheet != Sheet::Closed
            || !self.model.page.workspace()
            || self.model.page.peer().is_some()
        {
            return;
        }
        let mut v = Viewer::new(self.model.page.clone());
        v.selected = field(&device, "udid").into();
        v.items.push(device);
        self.viewer = Some(v);
    }
    pub fn close_viewer(&mut self) {
        if let Some(v) = self
            .viewer
            .take()
            .filter(|v| v.pending.is_none() && v.size.0 >= 64)
        {
            self.end_stream(v.close())
        }
    }
    pub fn viewer_control(&mut self, c: Control, tx: &mut Tx) {
        use Control::*;
        if c == Toggle {
            if self.viewer.is_some() {
                self.close_viewer()
            } else if self.model.page.workspace() || matches!(self.model.page, Page::RemoteTask(..))
            {
                let mut v = Viewer::new(self.model.page.clone());
                if let Page::RemoteTask(peer, task) = &self.model.page
                    && let Some(mac) = self.model.macs.get(peer)
                {
                    v.update_inventory(&mac.status[task.as_str()]);
                }
                self.viewer = Some(v);
            }
            return;
        }
        let Some(v) = &mut self.viewer else { return };
        if let Zoom(z) = c {
            return self.viewer_input(None, Some(z), tx);
        }
        if v.remote() && matches!(&c, Select(_) | Refresh) {
            if let Select(id) = c {
                if !v.items.iter().any(|x| v.id(x) == id)
                    || (id == v.selected && v.error.is_empty())
                {
                    return;
                }
                v.selected = id;
            } else if !v.error.is_empty() {
                // Retry with the host's choice if its tab list has changed.
                v.selected.clear();
            }
            v.reset_remote();
            return self.poll_viewer(tx);
        }
        if v.pending.is_some() {
            v.control = Some(c);
            return;
        }
        v.error.clear();
        v.due = 0.;
        match c {
            Select(id) if v.items.iter().any(|x| v.id(x) == id) => {
                v.pause_video();
                v.fallback = false;
                v.selected = id;
                v.text = TextEdit::default();
                v.pixels = None;
                v.cursor.clear();
                v.pointer = None;
                v.queued = None;
                v.input = false;
                v.decoder = Default::default();
                if !v.remote() && v.selected_item().is_some_and(|x| x["state"] == "shutdown") {
                    return self.device_request(Kind::Boot, "boot", json!({}));
                }
            }
            Type if !v.remote() && !v.selected.is_empty() && !v.text.text.is_empty() && v.input => {
                let mut draft = std::mem::take(&mut v.text);
                let text = std::mem::take(&mut draft.text);
                return self.device_request(Kind::Input, "typeText", json!({"text":text}));
            }
            Home if !v.remote() && !v.selected.is_empty() => {
                return self.device_request(Kind::Input, "pressButton", json!({"button":"home"}));
            }
            Refresh if !v.remote() => {
                v.pause_video();
                v.fallback = false;
                return self.device_request(Kind::List, "list", json!({"includeShutdown":true}));
            }
            _ => return,
        }
        self.poll_viewer(tx)
    }
    pub fn show_device(&mut self, udid: String, tx: &mut Tx) {
        if self.viewer.as_ref().is_some_and(|v| v.selected == udid) {
            return;
        }
        if self.viewer.is_none() {
            self.viewer_control(Control::Toggle, tx);
            if let Some(v) = &mut self.viewer {
                v.wanted = Some(udid)
            }
            return self.poll_viewer(tx);
        }
        let known = self
            .viewer
            .as_ref()
            .is_some_and(|v| v.items.iter().any(|x| v.id(x) == udid));
        if known {
            self.viewer_control(Control::Select(udid), tx)
        } else {
            self.viewer.as_mut().unwrap().wanted = Some(udid);
            self.viewer_control(Control::Refresh, tx)
        }
    }
    pub fn viewer_input(&mut self, scroll: Option<f64>, zoom: Option<f64>, tx: &mut Tx) {
        let Some(v) = &mut self.viewer else { return };
        let Some((x, y)) = v.pointer.or(zoom.map(|_| (0.5, 0.5))) else {
            return;
        };
        if !v.input || !self.visible || !self.focused || self.model.form.sheet != Sheet::Closed {
            return;
        }
        if !v.remote() {
            if zoom.is_some() || v.pending.is_some() {
                return;
            }
            let Some(g) = v.selected_item().map(|d| &d["geometry"]) else {
                return;
            };
            let (Some(w), Some(h)) = (g["pointWidth"].as_f64(), g["pointHeight"].as_f64()) else {
                return;
            };
            if let Some(scroll) = scroll {
                if scroll.abs() < 0.001 {
                    return;
                }
                let to = (y - scroll.signum() * 0.35).clamp(0.03, 0.97);
                return self.device_request(
                    Kind::Input,
                    "swipe",
                    json!({"fromX":x*w,"fromY":y*h,"toX":x*w,"toY":to*h,"durationMs":250}),
                );
            }
            return self.device_request(Kind::Input, "tap", json!({"x":x*w,"y":y*h}));
        }
        if v.cursor.is_empty() || v.selected.is_empty() || zoom.is_some() && !v.zooms {
            return;
        }
        if v.control.is_some() {
            return;
        }
        v.queue((x, y), scroll.map(|dy| (0., dy)), zoom);
        v.due = 0.;
        self.poll_viewer(tx)
    }
    fn device_request(&mut self, kind: Kind, method: &str, mut params: Value) {
        let Some(v) = &mut self.viewer else { return };
        if kind != Kind::List {
            params["udid"] = json!(v.selected)
        }
        self.request_frame(
            kind,
            "/api/device/rpc".into(),
            json!({"method":format!("device.{method}"),"params":params}),
        )
    }
    fn request_frame(&mut self, kind: Kind, path: String, body: Value) {
        let Some(v) = &mut self.viewer else { return };
        let id = self.model.requests.serial.next();
        v.pending = Some(id);
        let target = Target::Frame(Flight {
            id,
            kind,
            size: v.size,
            decoder: v.decoder.clone(),
            close: v.close(),
        });
        self.issue(api::Request {
            target,
            method: "POST",
            path,
            body,
        })
    }
    pub fn poll_viewer(&mut self, tx: &mut Tx) {
        if !self.watching() || self.preview {
            if let Some(v) = self.viewer.as_mut() {
                v.pause_video();
                v.queued = None;
            }
            return;
        }
        let Some(v) = self.viewer.as_mut() else {
            return;
        };
        if self.model.page != v.page {
            return self.close_viewer();
        }
        if v.pending.is_some() || !v.error.is_empty() || v.size.0 < 64 || tx.clock() < v.due {
            return;
        }
        if let Page::RemoteTask(peer, id) = &v.page {
            let path = format!("/api/remote/peers/{peer}/session-browser");
            let mut body = json!({"task":id,"stream":v.stream,"width":v.size.0,"height":v.size.1,"lowData":true});
            if !v.selected.is_empty() {
                body["tab"] = json!(v.selected)
            }
            if !v.cursor.is_empty() {
                body["cursor"] = json!(v.cursor)
            }
            if let Some(input) = v.take_gesture() {
                body["input"] = input;
            }
            self.request_frame(Kind::Remote, path, body);
        } else if v.selected.is_empty() {
            if v.items.is_empty() {
                self.device_request(Kind::List, "list", json!({"includeShutdown":true}))
            }
        } else {
            #[cfg(target_os = "macos")]
            if !v.fallback {
                if v.live.is_none() {
                    let id = self.model.requests.serial.next();
                    let request = video::Request::new(v, id);
                    self.issue(api::Request {
                        method: "",
                        path: String::new(),
                        body: Value::Null,
                        target: Target::Video(request),
                    });
                }
                return;
            }
            self.device_request(Kind::Shot, "screenshot", json!({"save":false}))
        }
    }
    pub fn frame_ready(&mut self, r: Flight, result: Result<Frame, String>, tx: &mut Tx) -> bool {
        let Some(v) = self.viewer.as_mut().filter(|v| v.pending == Some(r.id)) else {
            self.end_stream(r.close);
            return false;
        };
        v.pending = None;
        if let Some(c) = v.control.take()
            && (matches!(c, Control::Refresh)
                || matches!(&c,Control::Select(id) if v.items.iter().any(|x|v.id(x)==id))
                || (matches!(c, Control::Home | Control::Type)
                    && !v.remote()
                    && !v.selected.is_empty()))
        {
            self.viewer_control(c, tx);
            return true;
        }
        if r.kind == Kind::Remote && r.size != v.size {
            v.due = 0.;
            self.poll_viewer(tx);
            return false;
        }
        let frame = match result {
            Ok(f) => f,
            Err(err) => {
                v.pause_video();
                if v.remote() {
                    v.reset_remote();
                }
                v.error = err;
                v.input = false;
                return true;
            }
        };
        let data = frame.metadata;
        match r.kind {
            Kind::List => {
                v.items = list(&data["devices"]).to_vec();
                if v.items.is_empty() {
                    v.error =
                        "No simulator devices found. Check Xcode and installed runtimes.".into()
                }
                if let Some(id) = v.wanted.take()
                    && v.items.iter().any(|x| v.id(x) == id)
                {
                    v.selected = id
                }
                if v.selected_item().is_none_or(|x| x["state"] != "booted") {
                    v.selected.clear();
                    v.pixels = None;
                    v.input = false
                }
            }
            Kind::Boot => {
                if data["kind"] != "booted" {
                    v.error = "Could not boot this device. Check the simulator limit.".into();
                    v.selected.clear()
                } else if let Some(d) = v.items.iter_mut().find(|d| d["udid"] == v.selected) {
                    *d = data["device"].clone()
                }
            }
            Kind::Remote => {
                if !v.remote_picture(&data) {
                    return true;
                }
            }
            Kind::Shot => v.input = true,
            Kind::Input => {}
        }
        #[cfg(target_os = "macos")]
        if let Some(f) = frame.image {
            v.pixels = Some(rune::Pixels::from_rgba(f.width, f.height, f.pixels))
        }
        let delay = match r.kind {
            Kind::Remote if v.queued.is_some() => 0.,
            Kind::Remote if data["unchanged"] == true => 0.35,
            Kind::Remote => 0.08,
            Kind::Shot => 1.,
            _ => 0.02,
        };
        v.due = tx.clock() + delay;
        if v.error.is_empty() && (!v.selected.is_empty() || v.remote()) {
            tx.wake_at_key(wakes::VIEWER, v.due)
        }
        true
    }
}

#[test]
#[cfg(target_os = "macos")]
fn decodes_a_red_frame_from_both_sources() {
    // Synthetic solid red test pattern. HEVC VPS/SPS/PPS and a single length-prefixed IDR.
    let mut model = Model::new();
    let mut request = Flight {
        id: model.requests.serial.next(),
        kind: Kind::Remote,
        size: (128, 128),
        decoder: Default::default(),
        close: None,
    };
    let video=request.decode(json!({"parameters":["QAEMAf//AWAAAAMAkAAAAwAAAwAelZgJ", "QgEBAWAAAAMAkAAAAwAAAwAeoBAgIFllZpJMrwFoCAAAAwAIAAADAMhA", "RAHBcrQiQA=="],"packet":"AAAAGigBrx2A98+A//HMH8peFzOVrr6zWG148GPA"})).unwrap().image.unwrap();
    assert_eq!((video.width, video.height), (128, 128));
    assert!(video.pixels[0] > 200 && video.pixels[1] < 40 && video.pixels[2] < 40);
    request.kind = Kind::Shot;
    let shot=request.decode(json!({"bytesBase64":"iVBORw0KGgoAAAANSUhEUgAAABAAAAAQCAIAAACQkWg2AAAACXBIWXMAAAABAAAAAQBPJcTWAAAAF0lEQVR4nGP8x0AaYCFR/aiGUQ1DSAMAaw8BPJLkRBUAAAAASUVORK5CYII="})).unwrap().image.unwrap();
    assert_eq!((shot.width, shot.height), (16, 16));
    assert!(shot.pixels[0] > 200 && shot.pixels[1] < 40 && shot.pixels[2] < 40);
}
