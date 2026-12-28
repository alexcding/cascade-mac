//! A paired viewer can only act on the task tab and document it last saw.
//! Nothing is retained from a frame except its identity and pixel comparison key.
use super::*;
use cascade_webkit::{Document, Gesture};
use std::time::{Duration, Instant};
use uuid::Uuid;

const STALE: &str = "The page changed. Refresh the shared tab.";
const MAX_AGE: Duration = Duration::from_secs(30);

#[derive(Debug, PartialEq, Eq, Clone)]
struct Destination {
    viewer: String,
    stream: String,
    task: String,
    tab: u64,
    width: u32,
    height: u32,
}

impl Destination {
    fn from(args: &Value, task: &str, tab: u64) -> Option<Self> {
        let dimension = |key: &str| {
            args[key]
                .as_u64()
                .filter(|v| (64..=2048).contains(v))
                .map(|v| v as u32)
        };
        let viewer = field(args, "viewer");
        if viewer.is_empty() || viewer.len() > 256 {
            return None;
        }
        Some(Self {
            viewer: viewer.into(),
            stream: field(args, "stream").into(),
            task: task.into(),
            tab,
            width: dimension("width")?,
            height: dimension("height")?,
        })
    }
}

struct Picture {
    destination: Destination,
    document: Option<Document>,
    cursor: String,
    pixels: String,
    control: bool,
    time: Instant,
}
impl Picture {
    fn matches(&self, to: &Destination, doc: Option<&Document>, args: &Value) -> bool {
        self.destination == *to
            && self.time.elapsed() <= MAX_AGE
            && self.document.as_ref() == doc
            && !self.cursor.is_empty()
            && self.cursor == field(args, "cursor")
    }
}

struct Pending {
    destination: Destination,
    document: Option<Document>,
    previous: Option<Picture>,
    check: Option<Gesture>,
    started: Instant,
}

#[derive(Default)]
pub struct Sharing {
    frames: HashMap<String, Picture>,
    pending: HashMap<String, Pending>,
    zooms: HashMap<u64, (Document, Document)>,
    expiry: Option<f64>,
    /// Views the person at this Mac ended. A viewer that opens the tab again has a new stream.
    ended: std::collections::VecDeque<(String, String)>,
}

#[derive(serde::Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
struct Input {
    x: f64,
    y: f64,
    scroll: Option<f64>,
    scroll_x: Option<f64>,
    zoom: Option<f64>,
}
impl Input {
    fn parse(value: &Value) -> Option<Gesture> {
        let Self {
            x,
            y,
            scroll,
            scroll_x,
            zoom,
        } = serde_json::from_value(value.clone()).ok()?;
        if !(0.0..1.).contains(&x)
            || !(0.0..1.).contains(&y)
            || [scroll, scroll_x]
                .into_iter()
                .flatten()
                .any(|n| n.abs() > 2.)
            || zoom.is_some_and(|n| !(0.1..=10.).contains(&n))
        {
            return None;
        }
        Some(Gesture {
            x,
            y,
            vertical: scroll,
            horizontal: scroll_x,
            zoom,
        })
    }
}

fn requested_tab(args: &Value, tabs: &[Value], selected: Option<u64>) -> Option<u64> {
    let present = |id: &u64| {
        tabs.iter()
            .any(|t| field(t, "id").parse::<u64>() == Ok(*id))
    };
    // An old tab id must never fall back to the new selection.
    if !args["tab"].is_null() {
        return field(args, "tab").parse().ok().filter(present);
    }
    if !args["input"].is_null() {
        return None;
    }
    selected
        .filter(present)
        .or_else(|| field(tabs.first()?, "id").parse().ok())
}

impl State {
    // A zoom belongs to all viewers of one tab. A switch, closed stream,
    // host revocation or the last viewer timing out releases it.
    pub(super) fn restore_unwatched_zoom(&mut self, all: bool) {
        let Sharing {
            frames,
            pending,
            zooms,
            ..
        } = &mut self.host.sharing;
        zooms.retain(|tab, (before, after)| {
            if !all
                && (frames.values().any(|p| p.destination.tab == *tab)
                    || pending.values().any(|p| p.destination.tab == *tab))
            {
                return true;
            }
            if let Some(view) = self.web_views.live.get(tab) {
                view.restore_remote_zoom(before, after);
            }
            false
        });
    }

    pub fn expire_shared_frames(&mut self, tx: &mut Tx) {
        let sharing = &mut self.host.sharing;
        if sharing.expiry.is_some_and(|at| at > tx.clock()) {
            return;
        }
        let had_expiry = sharing.expiry.take().is_some();
        if sharing.pending.is_empty() && sharing.frames.is_empty() && sharing.zooms.is_empty() {
            if had_expiry {
                tx.cancel_wake(wakes::SHARED_FRAME);
            }
            return;
        }
        let now = Instant::now();
        sharing
            .frames
            .retain(|_, v| now.saturating_duration_since(v.time) < MAX_AGE);
        sharing
            .pending
            .retain(|_, v| now.saturating_duration_since(v.started) < MAX_AGE);
        if let Some(oldest) = sharing
            .frames
            .values()
            .map(|p| p.time)
            .chain(sharing.pending.values().map(|p| p.started))
            .min()
        {
            let due = tx.clock()
                + MAX_AGE
                    .saturating_sub(now.saturating_duration_since(oldest))
                    .as_secs_f64();
            sharing.expiry = Some(due);
            tx.wake_at_key(wakes::SHARED_FRAME, due);
        }
        self.restore_unwatched_zoom(false);
    }

    /// Whether a paired device is looking at this tab now.
    pub fn viewed_remotely(&self, tab: u64) -> bool {
        let sharing = &self.host.sharing;
        sharing.frames.values().any(|p| p.destination.tab == tab)
            || sharing.pending.values().any(|p| p.destination.tab == tab)
    }
    /// Ends every paired view of a tab. Sharing stays on, so a device may open it again.
    pub fn end_remote_view(&mut self, tab: u64) {
        let sharing = &mut self.host.sharing;
        let here = |to: &Destination| (to.tab == tab).then(|| (to.viewer.clone(), to.stream.clone()));
        let mut views: Vec<_> = sharing.frames.values().filter_map(|p| here(&p.destination)).collect();
        let waiting: Vec<_> = sharing
            .pending
            .iter()
            .filter(|(_, p)| p.destination.tab == tab)
            .map(|(key, _)| key.clone())
            .collect();
        views.extend(sharing.pending.values().filter_map(|p| here(&p.destination)));
        for view in views {
            if !sharing.ended.contains(&view) {
                sharing.ended.push_back(view)
            }
        }
        while sharing.ended.len() > 32 {
            sharing.ended.pop_front();
        }
        sharing.frames.retain(|_, p| p.destination.tab != tab);
        sharing.pending.retain(|_, p| p.destination.tab != tab);
        for key in waiting {
            self.answer_host(&key, Err("The person at the host Mac ended this view.".into()))
        }
        self.restore_unwatched_zoom(false);
    }
    fn permits_input(&self, tab: u64) -> bool {
        self.model.settings.remote["enabled"] == true
            && self.model.prefs.share_pages
            && self.model.settings.page_control
            && self.web_views.dialog.is_none()
            && self.model.form.sheet == Sheet::Closed
            && !self.model.requests.busy
            && self.stopping.is_none()
            && self.web_views.live.contains_key(&tab)
    }

    pub(super) fn share_tab(&mut self, key: &str, id: &str, args: &Value) {
        if let Err(error) = self.start_shared_page(key, id, args) {
            self.answer_host(key, Err(error.into()))
        }
        self.restore_unwatched_zoom(false);
    }
    fn start_shared_page(&mut self, key: &str, id: &str, args: &Value) -> Result<(), &'static str> {
        if !key.starts_with("browser-") {
            return Err("Invalid browser request.");
        }
        let viewer = field(args, "viewer");
        let sharing = &mut self.host.sharing;
        sharing.frames.retain(|_, p| p.time.elapsed() <= MAX_AGE);
        sharing
            .pending
            .retain(|_, p| p.started.elapsed() <= MAX_AGE);
        if args["close"] == true {
            if sharing.frames.get(viewer).is_some_and(|p| {
                p.destination.task == id && p.destination.stream == field(args, "stream")
            }) {
                sharing.frames.remove(viewer);
            }
            sharing.pending.retain(|_, p| {
                p.destination.viewer != viewer
                    || p.destination.stream != field(args, "stream")
                    || p.destination.task != id
            });
            self.answer_host(key, Ok(Value::Null));
            return Ok(());
        }
        let view = (viewer.to_owned(), field(args, "stream").to_owned());
        if sharing.ended.contains(&view) {
            return Err("The person at the host Mac ended this view.");
        }
        if !self.model.prefs.share_pages {
            return Err("Enable Share browser tabs in Remote settings on the host.");
        }
        if sharing.pending.len() >= 4
            || sharing
                .pending
                .values()
                .any(|p| p.destination.viewer == viewer)
        {
            return Err("A browser frame is already in progress.");
        }
        let page = Page::Task(id.into());
        let tabs = self.shared_tabs(&page);
        let selected = self
            .model
            .browser
            .workspaces
            .get(&page)
            .and_then(|w| w.selected);
        let tab = requested_tab(args, &tabs, selected)
            .ok_or("Open that browser tab in this task on the host Mac.")?;
        let to = Destination::from(args, id, tab).ok_or("Invalid browser viewport.")?;
        let view = self.web_views.live.get(&tab).ok_or(STALE)?;
        let current = view.document();
        let previous = self
            .host
            .sharing
            .frames
            .remove(viewer)
            .filter(|p| p.matches(&to, current.as_ref(), args));
        let input = !args["input"].is_null();
        let mut check = None;
        if input {
            if !self.permits_input(tab) {
                return Err("Browser control is turned off or a dialog is open on the host.");
            }
            let picture = previous.as_ref().filter(|p| p.control).ok_or(STALE)?;
            let doc = picture.document.as_ref().ok_or(STALE)?;
            let gesture = Input::parse(&args["input"]).ok_or("Invalid browser gesture.")?;
            if gesture.tap() {
                if !args["seen"].is_null() && field(args, "seen") != picture.cursor {
                    return Err(STALE);
                }
                // Compare against a fresh snapshot before WebKit receives a click.
                check = Some(gesture);
            } else if !view.gesture(doc, gesture) {
                return Err(STALE);
            } else if gesture.zoom.is_some()
                && let Some(after) = view.document()
            {
                let zooms = &mut self.host.sharing.zooms;
                let first = zooms
                    .remove(&tab)
                    .filter(|(_, expected)| expected.same_scale(doc))
                    .map_or_else(|| doc.clone(), |(original, _)| original);
                if !first.same_scale(&after) {
                    zooms.insert(tab, (first, after));
                }
            }
        }
        let previous =
            previous.filter(|_| check.is_some() || (!input && args["lowData"].is_boolean()));
        self.capture_shared_page(
            key.to_owned(),
            Pending {
                destination: to,
                document: view.document(),
                previous,
                check,
                started: Instant::now(),
            },
        )
    }

    fn capture_shared_page(&mut self, key: String, pending: Pending) -> Result<(), &'static str> {
        let wake = self.wake.get().cloned().ok_or(STALE)?;
        let tx = self.send.clone();
        let to = &pending.destination;
        let tab = to.tab;
        let view = self.web_views.live.get(&tab).ok_or(STALE)?;
        let page = Page::Task(to.task.clone());
        let generation = self.host.share_generation;
        let reply = key.clone();
        view.capture(
            to.width,
            to.height,
            pending.previous.as_ref().map(|p| p.pixels.as_str()),
            move |encoded| {
                let result = encoded.and_then(|bytes| serde_json::from_slice::<Value>(bytes).ok());
                let _ = tx.send(Interaction::Captured {
                    key: reply,
                    page,
                    tab,
                    generation,
                    result,
                });
                wake();
            },
        );
        self.host.sharing.pending.insert(key, pending);
        Ok(())
    }
    pub fn finish_capture(
        &mut self,
        key: String,
        page: Page,
        tab: u64,
        generation: u64,
        result: Option<Value>,
    ) {
        match self.shared_page_result(&key, &page, tab, generation, result) {
            Ok(Some(data)) => self.answer_host(&key, Ok(data)),
            Ok(None) => {}
            Err(e) => self.answer_host(&key, Err(e.into())),
        }
        self.restore_unwatched_zoom(false);
    }
    fn shared_page_result(
        &mut self,
        key: &str,
        page: &Page,
        tab: u64,
        generation: u64,
        result: Option<Value>,
    ) -> Result<Option<Value>, &'static str> {
        let mut pending = self.host.sharing.pending.remove(key).ok_or(STALE)?;
        let to = &pending.destination;
        if self.model.settings.remote["enabled"] != true
            || !self.model.prefs.share_pages
            || generation != self.host.share_generation
            || tab != to.tab
            || pending.started.elapsed() > MAX_AGE
            || !matches!(page,Page::Task(id) if *id==to.task && self.model.library.tasks.iter().any(|t|t.id==*id))
        {
            return Err(STALE);
        }
        let tabs = self.shared_tabs(page);
        if !tabs
            .iter()
            .any(|t| field(t, "id").parse::<u64>() == Ok(tab))
        {
            return Err(STALE);
        }
        let view = self.web_views.live.get(&tab).ok_or(STALE)?;
        let mut data = result.ok_or("Could not capture the shared tab.")?;
        let pixels = data
            .as_object_mut()
            .and_then(|v| v.remove("_pixels"))
            .and_then(|v| v.as_str().map(str::to_owned))
            .filter(|v| v.len() == 44)
            .ok_or(STALE)?;
        let document = view.document();
        let allowed = self.permits_input(tab) && document.is_some() && document == pending.document;
        let same = data["unchanged"] == true;
        if let Some(gesture) = pending.check.take() {
            let before = pending.previous.take().ok_or(STALE)?;
            if !allowed || !before.control || before.document != document {
                return Err(STALE);
            }
            if same && pixels == before.pixels {
                if !view.gesture(document.as_ref().ok_or(STALE)?, gesture) {
                    return Err(STALE);
                }
                pending.document = view.document();
                self.capture_shared_page(key.into(), pending)?;
                return Ok(None);
            }
            data["missedTap"] = json!(true);
        }
        let cursor = if same {
            pending
                .previous
                .filter(|p| p.pixels == pixels && p.document == document)
                .ok_or(STALE)?
                .cursor
        } else {
            if !data["packet"].is_string() || !data["parameters"].is_array() {
                return Err(STALE);
            }
            Uuid::new_v4().to_string()
        };
        data["tab"] = json!(tab.to_string());
        data["tabs"] = Value::Array(tabs);
        data["cursor"] = json!(cursor);
        data["document"] = json!(document.as_ref().map(|d| format!("{tab}-{}", d.id)));
        data["acceptsInput"] = json!(allowed);
        data["zooms"] = json!(allowed);
        let frames = &mut self.host.sharing.frames;
        if frames.len() >= 16
            && let Some(old) = frames
                .iter()
                .min_by_key(|(_, p)| p.time)
                .map(|(k, _)| k.clone())
        {
            frames.remove(&old);
        }
        frames.insert(
            to.viewer.clone(),
            Picture {
                destination: pending.destination,
                document,
                cursor,
                pixels,
                control: allowed,
                time: Instant::now(),
            },
        );
        Ok(Some(data))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn tab_args() -> Value {
        json!({"viewer":"device-1","tab":"7","width":550,"height":690,"cursor":"frame-1","stream":"stream-1"})
    }

    #[test]
    fn a_closed_or_invalid_tab_never_falls_back_to_the_current_tab() {
        let tabs = [json!({"id":"2"}), json!({"id":"7"})];
        assert_eq!(requested_tab(&json!({}), &tabs, Some(7)), Some(7));
        assert_eq!(requested_tab(&json!({}), &tabs, None), Some(2));
        for tab in [
            json!("closed"),
            json!("3"),
            json!(2),
            json!("-1"),
            json!(""),
        ] {
            assert!(requested_tab(&json!({"tab":tab}), &tabs, Some(7)).is_none());
        }
        assert!(requested_tab(&json!({"input":{"x":0.5,"y":0.5}}), &tabs, Some(7)).is_none());
        assert_eq!(requested_tab(&tab_args(), &tabs, Some(2)), Some(7));
    }

    #[test]
    fn frame_identity_requires_same_viewer_page_stream_dimensions_and_recent_cursor() {
        let args = tab_args();
        let to = Destination::from(&args, "task", 7).unwrap();
        let mut frame = Picture {
            destination: to.clone(),
            document: None,
            cursor: "frame-1".into(),
            pixels: "test".into(),
            control: false,
            time: Instant::now(),
        };
        assert!(frame.matches(&to, None, &args));
        for (key, value) in [
            ("viewer", json!("other")),
            ("width", json!(551)),
            ("height", json!(550)),
            ("stream", json!("other")),
            ("cursor", json!("old")),
        ] {
            let mut changed = args.clone();
            changed[key] = value;
            let other = Destination::from(&changed, "task", 7).unwrap();
            assert!(!frame.matches(&other, None, &changed), "{key}");
        }
        for (task, tab) in [("other", 7), ("task", 9)] {
            assert!(!frame.matches(&Destination::from(&args, task, tab).unwrap(), None, &args));
        }
        frame.time -= MAX_AGE + Duration::from_secs(1);
        assert!(!frame.matches(&to, None, &args));
    }

    #[test]
    fn taps_scroll_and_zoom_are_the_only_inputs() {
        let p = json!({"x":0.2,"y":0.7});
        assert!(Input::parse(&p).unwrap().tap());
        for extra in [
            json!({"zoom":2}),
            json!({"scroll":0.}),
            json!({"scrollX":-2}),
            json!({"scroll":1,"scrollX":-1}),
        ] {
            let mut v = p.clone();
            v.as_object_mut()
                .unwrap()
                .extend(extra.as_object().unwrap().clone());
            assert!(!Input::parse(&v).unwrap().tap());
        }
        for extra in [
            json!({"x":1.0}),
            json!({"y":-0.5}),
            json!({"zoom":0}),
            json!({"text":"abc"}),
            json!({"scroll":2.2}),
            json!({"scrollX":-2.1}),
            json!({"zoom":12}),
            json!({"key":"enter"}),
        ] {
            let mut v = p.clone();
            v.as_object_mut()
                .unwrap()
                .extend(extra.as_object().unwrap().clone());
            assert!(Input::parse(&v).is_none());
        }
    }

    #[test]
    fn a_view_ended_on_the_host_stays_ended_until_opened_again() {
        let mut s = State::new();
        preview::dashboard(&mut s);
        s.model.prefs.share_pages = true;
        let picture = |tab| Picture {
            destination: Destination::from(&tab_args(), "task", tab).unwrap(),
            document: None,
            cursor: "seen".into(),
            pixels: String::new(),
            time: Instant::now(),
            control: true,
        };
        s.host.sharing.frames.insert("device-1".into(), picture(7));
        s.host.sharing.frames.insert("device-2".into(), picture(8));
        assert!(s.viewed_remotely(7) && !s.viewed_remotely(9));
        s.end_remote_view(7);
        assert!(!s.viewed_remotely(7) && s.viewed_remotely(8));
        let mut args = tab_args();
        let refused = s.start_shared_page("browser-1", "task", &args);
        assert_eq!(refused, Err("The person at the host Mac ended this view."));
        args["stream"] = json!("opened-again");
        assert_ne!(s.start_shared_page("browser-2", "task", &args), refused);
    }
    #[test]
    fn control_is_independent_session_only_and_revoked_with_hosting_or_sharing() {
        let mut s = State::new();
        preview::dashboard(&mut s);
        let mut tx = Tx::default();
        s.model.prefs.share_pages = true;
        s.act(Action::PageControl(true), &mut tx);
        assert!(!s.model.settings.page_control);
        s.act(Action::Preferences(Section::Remote), &mut tx);
        s.act(Action::PageControl(true), &mut tx);
        assert!(s.model.settings.page_control);
        assert!(!s.permits_input(7));
        let saved = serde_json::to_value(&s.model.prefs).unwrap();
        assert!(saved.get("page_control").is_none());
        let generation = s.host.share_generation;
        s.host.sharing.frames.insert(
            "device-1".into(),
            Picture {
                destination: Destination::from(&tab_args(), "task", 7).unwrap(),
                document: None,
                cursor: "old".into(),
                pixels: String::new(),
                time: Instant::now(),
                control: true,
            },
        );
        s.act(Action::ToggleSharePages, &mut tx);
        assert!(!s.model.settings.page_control);
        assert!(s.host.sharing.frames.is_empty());
        assert_ne!(s.host.share_generation, generation);
        s.act(Action::ToggleSharePages, &mut tx);
        assert!(!s.model.settings.page_control);
        s.act(Action::PageControl(true), &mut tx);
        assert!(s.model.settings.page_control);
        let id = s.model.requests.begin(Read::Remote);
        s.reply(
            Target::Read(Read::Remote, id),
            Ok(json!({"enabled":false})),
            &mut tx,
        );
        assert!(!s.model.settings.page_control);
        s.act(Action::PageControl(true), &mut tx);
        assert!(!s.model.settings.page_control);
    }
}
