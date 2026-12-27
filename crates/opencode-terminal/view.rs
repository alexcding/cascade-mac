use opencode_feature_terminal_surface as surface;
use opencode_kit::client::Server;
use opencode_ui::palette::{Pal, pal};
use rune::{AppSpec, Cx, El, embed::LayerHost};
use rune_knobs::Knobs;
use std::{
    cell::Cell,
    ffi::c_void,
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
    time::{Duration, Instant},
};
use surface::{TerminalPane, TerminalSurfaceHost};

const KEY: &str = surface::STORY_WORKSPACE_KEY;

#[derive(Default)]
struct State {
    pane: TerminalPane,
    knobs: Knobs,
    scale: f32,
    size: (f32, f32),
    theme: terminal::TerminalTheme,
    smoothing: rune::FontSmoothing,
    focus: bool,
    wake: Arc<AtomicBool>,
    deadline: Cell<Option<Instant>>,
}

impl opencode_kernel::AppEnv for State {}
impl opencode_kernel::AppFeedback for State {}
impl opencode_kernel::AppOverlays for State {}
impl TerminalSurfaceHost for State {
    fn terminal(&self) -> &TerminalPane {
        &self.pane
    }
    fn terminal_mut(&mut self) -> &mut TerminalPane {
        &mut self.pane
    }
    fn is_story_stage(&self) -> bool {
        true
    }
    // poll_terminal reapplies the host theme on the first frame and when
    // appearance changes. Resolve it from the same palette as the pane fill.
    fn terminal_dark_default(&self) -> bool {
        self.theme.dark
    }
    fn terminal_theme(&self, _: bool) -> terminal::TerminalTheme {
        self.theme.clone()
    }
    fn terminal_palette(&self, _: bool, _: Option<rune::SystemContrast>, _: bool) -> Arc<Pal> {
        self.palette()
    }
    fn session_directory(&self, _: &str) -> Option<&str> {
        None
    }
    fn live_server(&self) -> Option<&Server> {
        None
    }
    fn knobs(&self) -> &Knobs {
        &self.knobs
    }
    fn keeping_keyboard(&mut self, f: &mut dyn FnMut(&mut dyn TerminalSurfaceHost)) {
        f(self);
    }
}

fn view(state: &State, _: &mut Cx<State>) -> El {
    let colors = state.palette();
    let root = rune::col().w_full().h_full().fill(colors.bg_base);
    if state.pane.workspaces.is_empty() {
        return root;
    }
    root.child(surface::grid::render_terminal_pane(
        state,
        &colors,
        KEY,
        None,
        state.size,
        state.scale,
        state.focus,
        true,
    ))
}

// AppKit owns one LayerHost per mounted view on the main thread. The only
// object passed to the socket queue is an independent, thread-safe StreamHandle.
use std::ffi::{CStr, CString, c_char};
use terminal::{
    GhosttyKey, GridPoint, MouseBtn, MouseInput, MouseKind, ScrollOp, SelectionOp, StreamHandle,
};
// Rune's renderer holds GPU resources even after trim_memory. A hidden tab
// keeps only its stream and state. A single detached renderer can be reused
// by the next visible tab, with independent hosts for simultaneous panes.
// AppKit owns the cache on its main actor. A Rust thread-local destructor
// would release the runtime after Rune's own thread-local state has gone away.
#[derive(Default)]
struct RendererCache(Option<LayerHost<State>>);

#[unsafe(no_mangle)]
extern "C" fn oc_cache_new() -> *mut RendererCache {
    Box::into_raw(Box::default())
}
#[unsafe(no_mangle)]
unsafe extern "C" fn oc_cache_drop(cache: *mut RendererCache) {
    drop(unsafe { Box::from_raw(cache) })
}

struct Host {
    parked: State,
    active: Option<LayerHost<State>>,
}
impl Host {
    fn state(&self) -> &State {
        self.active
            .as_ref()
            .map_or(&self.parked, |h| &h.runtime().state)
    }
    fn update(&mut self, f: impl FnOnce(&mut State)) {
        if let Some(h) = self.active.as_mut() {
            h.runtime_mut().update(|s, _| f(s));
        } else {
            f(&mut self.parked)
        }
    }
    fn resume(
        &mut self,
        layer: *mut c_void,
        cache: &mut RendererCache,
    ) -> Option<&mut LayerHost<State>> {
        if self.active.is_none() {
            let size = self.parked.size;
            let scale = self.parked.scale;
            let mut renderer = if let Some(mut cached) = cache.0.take() {
                // SAFETY: the owning view retains its CAMetalLayer until oc_trim or oc_drop.
                unsafe { cached.attach_core_animation_layer(layer, size, scale) }.ok()?;
                cached
            } else {
                let spec = AppSpec::new("Cascade terminal", size, State::default, view);
                let empty = State::default();
                let wake = empty.wake.clone();
                unsafe {
                    LayerHost::from_core_animation_layer(
                        layer,
                        &spec,
                        empty,
                        size,
                        scale,
                        self.parked.theme.dark,
                        Arc::new(move || wake.store(true, Ordering::Release)),
                    )
                }
                .map_err(|e| eprintln!("OpenCode renderer: {e}"))
                .ok()?
            };
            renderer
                .runtime_mut()
                .set_system_dark(self.parked.theme.dark);
            renderer
                .runtime_mut()
                .set_font_smoothing(self.parked.smoothing);
            renderer.runtime_mut().update(|s, _| {
                self.parked.wake = s.wake.clone();
                self.parked.wake.store(true, Ordering::Release);
                *s = std::mem::take(&mut self.parked);
            });
            self.active = Some(renderer);
        }
        self.active.as_mut()
    }
    fn hide(&mut self, cache: &mut RendererCache) {
        if let Some(mut renderer) = self.active.take() {
            renderer.detach_surface();
            renderer.runtime_mut().update(|s, _| {
                self.parked = std::mem::take(s);
                s.wake = self.parked.wake.clone();
            });
            renderer.trim_memory(true);
            cache.0 = Some(renderer);
        }
    }
}
impl State {
    fn palette(&self) -> Arc<Pal> {
        let mut colors = pal(self.theme.dark);
        let bg = self.theme.bg.to_rune();
        let fg = self.theme.fg.to_rune();
        let selection = match self.theme.bg {
            terminal::Rgb {
                r: 247,
                g: 247,
                b: 247,
            } => terminal::Rgb::new(201, 208, 217).to_rune(),
            terminal::Rgb {
                r: 33,
                g: 33,
                b: 33,
            } => terminal::Rgb::new(48, 48, 48).to_rune(),
            _ => colors.selection,
        };
        if colors.bg_base != bg || colors.term_fg != fg || colors.selection != selection {
            let custom = Arc::make_mut(&mut colors);
            custom.bg_base = bg;
            custom.term_fg = fg;
            custom.selection = selection;
        }
        colors
    }

    fn tab(&self) -> &surface::TerminalTab {
        &self.pane.workspaces[KEY].tabs[0]
    }
}
fn string<'a>(p: *const c_char) -> &'a str {
    if p.is_null() {
        return "";
    }
    unsafe { CStr::from_ptr(p) }.to_str().unwrap_or("")
}
#[unsafe(no_mangle)]
unsafe extern "C" fn oc_new(w: f32, h: f32, scale: f32, id: *const c_char) -> *mut Host {
    // Register once, before OpenCode measures its first grid. Rune borrows
    // the embedded TTFs directly, including for concurrently visible panes.
    static FONTS: std::sync::Once = std::sync::Once::new();
    FONTS.call_once(|| {
        for face in [
            include_bytes!("fonts/JetBrainsMono-Regular.ttf").as_slice(),
            include_bytes!("fonts/JetBrainsMono-Italic.ttf"),
            include_bytes!("fonts/JetBrainsMono-Bold.ttf"),
            include_bytes!("fonts/JetBrainsMono-BoldItalic.ttf"),
        ] {
            rune::text::add_static_font(face);
        }
    });
    let size = (w, h);
    let mut s = State {
        scale,
        size,
        theme: surface::theme_from_pal(&pal(true)),
        ..Default::default()
    };
    s.knobs.set(&surface::TERM_SIZE, 13.);
    let config = terminal::TerminalConfig {
        theme: s.theme.clone(),
        ..Default::default()
    };
    if surface::insert_stream_terminal(&mut s, KEY, string(id), "Terminal", 1, config, None, &[])
        .is_none()
    {
        return std::ptr::null_mut();
    }
    Box::into_raw(Box::new(Host {
        parked: s,
        active: None,
    }))
}
#[unsafe(no_mangle)]
unsafe extern "C" fn oc_drop(p: *mut Host) {
    drop(unsafe { Box::from_raw(p) })
}
#[unsafe(no_mangle)]
extern "C" fn oc_stream(h: &Host) -> *mut StreamHandle {
    Box::into_raw(Box::new(h.state().tab().backend.stream().unwrap().clone()))
}
#[unsafe(no_mangle)]
unsafe extern "C" fn oc_stream_drop(p: *mut StreamHandle) {
    drop(unsafe { Box::from_raw(p) })
}
#[unsafe(no_mangle)]
unsafe extern "C" fn oc_feed(s: &StreamHandle, p: *const u8, n: usize) {
    if n > 0 {
        s.feed(unsafe { std::slice::from_raw_parts(p, n) })
    }
}
#[unsafe(no_mangle)]
extern "C" fn oc_wait(s: &StreamHandle) -> bool {
    s.wait_for_stream()
}
#[unsafe(no_mangle)]
extern "C" fn oc_drain(s: &StreamHandle) -> bool {
    s.drain()
}
#[unsafe(no_mangle)]
extern "C" fn oc_grid(s: &StreamHandle, c: u16, r: u16, x: u32, y: u32) {
    s.resize(c, r, x, y)
}
#[unsafe(no_mangle)]
extern "C" fn oc_trim(h: &mut Host, cache: &mut RendererCache) {
    h.hide(cache);
}
#[unsafe(no_mangle)]
extern "C" fn oc_style(
    h: &mut Host,
    font: *const c_char,
    sz: f32,
    weight: f32,
    dark: bool,
    colors: *const u32,
    thicken: bool,
) {
    let family = string(font);
    // The macOS pipeline dilates light ink more heavily. On the bundled
    // face, whole-pixel hinted strokes match Cascade's previous dark grid.
    let smoothing = if !thicken {
        rune::FontSmoothing::Off
    } else if dark && family == "JetBrains Mono" {
        rune::FontSmoothing::Hinted
    } else {
        rune::FontSmoothing::On
    };
    surface::set_custom_font(family);
    let mut theme = surface::theme_from_pal(&pal(dark));
    if !colors.is_null() {
        let rgb = |i: usize| {
            let c = unsafe { *colors.add(i) };
            terminal::Rgb {
                r: (c >> 16) as u8,
                g: (c >> 8) as u8,
                b: c as u8,
            }
        };
        theme.fg = rgb(0);
        theme.bg = rgb(1);
        theme.cursor = rgb(2);
        for (i, c) in theme.ansi_base.iter_mut().enumerate() {
            *c = rgb(i + 3)
        }
    }
    // Cached rows can outlive a weight change with identical cell metrics.
    let id = &h.state().tab().id;
    surface::grid::trim_hidden_rows(|cached| cached != id.as_str());
    if let Some(renderer) = h.active.as_mut() {
        renderer.runtime_mut().set_system_dark(dark);
        renderer.runtime_mut().set_font_smoothing(smoothing);
    }
    h.update(|s| {
        s.smoothing = smoothing;
        s.theme = theme.clone();
        s.pane.painted_dark.set(Some(dark));
        s.knobs.set(&surface::TERM_SIZE, sz);
        s.knobs.set(&surface::TERM_WEIGHT, weight);
        s.pane.workspaces.get_mut(KEY).unwrap().tabs[0]
            .session
            .set_theme(theme);
        s.wake.store(true, Ordering::Release)
    });
}
#[unsafe(no_mangle)]
extern "C" fn oc_grid_inset() -> f32 {
    const { assert!(surface::grid::PAD_X == surface::grid::PAD_Y) }
    surface::grid::PAD_X
}

#[unsafe(no_mangle)]
extern "C" fn oc_layout(
    h: &mut Host,
    width: f32,
    height: f32,
    scale: f32,
    focus: bool,
    x: &mut f32,
    y: &mut f32,
) {
    if let Some(r) = h.active.as_mut() {
        r.resize((width, height), scale);
    }
    h.update(|s| {
        s.focus = focus;
        s.scale = scale;
        s.size = (width, height);
        s.wake.store(true, Ordering::Release)
    });
    let (choice, style) = surface::grid::terminal_font_style(&h.state().knobs);
    (*x, *y) = surface::grid::cell_metrics_at(choice, style, scale);
}
#[unsafe(no_mangle)]
extern "C" fn oc_frame(
    h: &mut Host,
    layer: *mut c_void,
    cache: &mut RendererCache,
    capturing: bool,
) -> bool {
    let Some(h) = h.resume(layer, cache) else {
        return false;
    };
    let rt = h.runtime_mut();
    let dirty = rt.state.pane.dirty_flag.load(Ordering::Acquire);
    let wake = rt.state.wake.swap(false, Ordering::AcqRel);
    // Pump queued GPU readbacks even when the terminal itself has gone idle.
    if !capturing
        && !dirty
        && !wake
        && !rt.state.deadline.get().is_some_and(|t| Instant::now() >= t)
    {
        return false;
    }
    if dirty {
        rt.update(|s, tx| {
            surface::poll_terminal(s, tx);
        });
    }
    let frame = h.frame();
    let state = &h.runtime().state;
    if frame.animating {
        state.wake.store(true, Ordering::Release)
    }
    state.deadline.set(
        frame
            .wake_after_secs
            .and_then(|s| Duration::try_from_secs_f64(s).ok())
            .and_then(|d| Instant::now().checked_add(d)),
    );
    frame.drew
}
// Mirror OpenCode's input::reset_view for AppKit's three input paths.
fn input_session(h: &Host) -> &surface::TabSession {
    let session = &h.state().tab().session;
    session.select(SelectionOp::Clear);
    if !session.snapshot().scrollbar.at_bottom {
        session.scroll(ScrollOp::Bottom);
    }
    session
}

#[unsafe(no_mangle)]
unsafe extern "C" fn oc_raw(h: &Host, p: *const u8, n: usize) {
    if n > 0 {
        input_session(h).write_bytes(unsafe { std::slice::from_raw_parts(p, n) });
    }
}

type Capture = Arc<std::sync::Mutex<Option<Vec<u8>>>>;
#[unsafe(no_mangle)]
extern "C" fn oc_capture(h: &mut Host) -> *mut Capture {
    let Some(r) = h.active.as_mut() else {
        return std::ptr::null_mut();
    };
    let result = Capture::default();
    let output = result.clone();
    r.runtime_mut().update(|s, tx| {
        s.wake.store(true, Ordering::Release);
        tx.capture_frame(move |_: &mut State, frame, _| {
            let png = frame
                .ok()
                .and_then(|pixels| pixels.to_png())
                .unwrap_or_default();
            *output.lock().unwrap() = Some(png);
        });
    });
    Box::into_raw(Box::new(result))
}
#[unsafe(no_mangle)]
extern "C" fn oc_captured(c: &Capture, size: &mut usize) -> *const u8 {
    let data = c.lock().unwrap();
    match data.as_ref() {
        None => std::ptr::null(),
        Some(png) => {
            *size = png.len();
            png.as_ptr()
        }
    }
}
#[unsafe(no_mangle)]
unsafe extern "C" fn oc_capture_drop(c: *mut Capture) {
    drop(unsafe { Box::from_raw(c) });
}

#[unsafe(no_mangle)]
extern "C" fn oc_input(
    h: &Host,
    context: *mut c_void,
    deliver: extern "C" fn(*mut c_void, *const u8, usize),
) {
    if let surface::TabSession::Attached(s) = &h.state().tab().session {
        let bytes = s.take_input();
        if !bytes.is_empty() {
            deliver(context, bytes.as_ptr(), bytes.len())
        }
    }
}
#[unsafe(no_mangle)]
extern "C" fn oc_key(h: &Host, code: u16, mods: u8, text: *const c_char, plain: u32) {
    use GhosttyKey::*;
    let key = match code {
        0 => A,
        1 => S,
        2 => D,
        3 => F,
        4 => H,
        5 => G,
        6 => Z,
        7 => X,
        8 => C,
        9 => V,
        11 => B,
        12 => Q,
        13 => W,
        14 => E,
        15 => R,
        16 => Y,
        17 => T,
        18 => Digit1,
        19 => Digit2,
        20 => Digit3,
        21 => Digit4,
        22 => Digit6,
        23 => Digit5,
        24 => Equal,
        25 => Digit9,
        26 => Digit7,
        27 => Minus,
        28 => Digit8,
        29 => Digit0,
        30 => BracketRight,
        31 => O,
        32 => U,
        33 => BracketLeft,
        34 => I,
        35 => P,
        36 | 76 => Enter,
        37 => L,
        38 => J,
        39 => Quote,
        40 => K,
        41 => Semicolon,
        42 => Backslash,
        43 => Comma,
        44 => Slash,
        45 => N,
        46 => M,
        47 => Period,
        48 => Tab,
        49 => Space,
        50 => Backquote,
        51 => Backspace,
        53 => Escape,
        115 => Home,
        116 => PageUp,
        117 => Delete,
        119 => End,
        121 => PageDown,
        123 => ArrowLeft,
        124 => ArrowRight,
        125 => ArrowDown,
        126 => ArrowUp,
        122 => F1,
        120 => F2,
        99 => F3,
        118 => F4,
        96 => F5,
        97 => F6,
        98 => F7,
        100 => F8,
        101 => F9,
        109 => F10,
        103 => F11,
        111 => F12,
        _ => Unidentified,
    };
    let mut k = terminal::KeyInput::press(key);
    k.shift = mods & 1 != 0;
    k.ctrl = mods & 2 != 0;
    k.alt = mods & 4 != 0;
    k.unshifted_codepoint = (plain > 0).then_some(plain);
    if !string(text).is_empty() {
        k.text = Some(string(text).to_owned())
    }
    input_session(h).send_key(k);
}
#[unsafe(no_mangle)]
extern "C" fn oc_paste(h: &Host, text: *const c_char) {
    input_session(h).paste(string(text))
}
#[unsafe(no_mangle)]
extern "C" fn oc_mouse(h: &Host, op: i32, col: u16, row: u16, x: f32, y: f32, mods: u8) {
    let s = &h.state().tab().session;
    let p = GridPoint::Viewport { col, row };
    match op {
        0 => s.select(SelectionOp::Clear),
        1 if mods & 1 != 0 && !s.peek().mouse_tracking => s.select(SelectionOp::Extend(p)),
        1 => s.select(SelectionOp::Range {
            start: p,
            end: p,
            rectangular: mods & 4 != 0,
        }),
        2 => s.select(SelectionOp::Word(p)),
        3 => s.select(SelectionOp::Line(p)),
        4 => s.select(SelectionOp::Extend(p)),
        5 => s.select(SelectionOp::All),
        6 => surface::grid::scroll_by_px(h.state().tab(), s.peek().alt_screen, x, 1.0),
        _ => s.send_mouse(MouseInput {
            x_px: x,
            y_px: y,
            kind: match op {
                8 => MouseKind::Release,
                9 => MouseKind::Move,
                _ => MouseKind::Press,
            },
            button: match op {
                10 => MouseBtn::WheelUp,
                11 => MouseBtn::WheelDown,
                _ => MouseBtn::Left,
            },
            shift: mods & 1 != 0,
            ctrl: mods & 2 != 0,
            alt: mods & 4 != 0,
            cmd: false,
        }),
    }
}
#[unsafe(no_mangle)]
extern "C" fn oc_clear_screen(h: &Host) {
    h.state().tab().session.clear_screen();
}
#[unsafe(no_mangle)]
extern "C" fn oc_scroll_to_edge(h: &Host, bottom: bool) {
    h.state().tab().session.scroll(if bottom {
        ScrollOp::Bottom
    } else {
        ScrollOp::Top
    });
}
#[unsafe(no_mangle)]
extern "C" fn oc_find(h: &Host, query: *const c_char) {
    let text = string(query);
    h.state()
        .tab()
        .session
        .find((!text.is_empty()).then(|| text.to_owned()));
}
#[unsafe(no_mangle)]
extern "C" fn oc_find_step(h: &Host, older: bool) {
    h.state().tab().session.find_step(older);
}
#[unsafe(no_mangle)]
extern "C" fn oc_cursor(h: &Host, col: &mut u16, row: &mut u16) {
    let frame = h.state().tab().session.peek();
    *col = frame.cursor.col;
    *row = frame.cursor.row;
}
#[unsafe(no_mangle)]
extern "C" fn oc_tracking(h: &Host) -> bool {
    h.state().tab().session.peek().mouse_tracking
}
#[unsafe(no_mangle)]
extern "C" fn oc_text(h: &Host, op: i32, col: u16, row: u16) -> *mut c_char {
    let s = &h.state().tab().session;
    let value = match op {
        1 => s.selected_text(),
        2 => s.hyperlink_at(col, row).or_else(|| {
            use surface::links::Target;
            Some(match surface::links::at(&s.snapshot(), col, row)? {
                Target::Url(url) => url,
                Target::File {
                    path,
                    line: Some(n),
                } => format!("{path}:{n}"),
                Target::File { path, line: None } => path,
            })
        }),
        3 => Some(s.peek().pwd.clone()),
        4 => s.peek().find.as_ref().map(|f| f.total.to_string()),
        _ => Some(
            s.snapshot()
                .screen_rows
                .iter()
                .map(|r| r.trimmed_text().to_string())
                .collect::<Vec<_>>()
                .join("\n"),
        ),
    };
    value
        .and_then(|v| CString::new(v).ok())
        .map_or(std::ptr::null_mut(), CString::into_raw)
}
#[unsafe(no_mangle)]
unsafe extern "C" fn oc_free(p: *mut c_char) {
    drop(unsafe { CString::from_raw(p) })
}
