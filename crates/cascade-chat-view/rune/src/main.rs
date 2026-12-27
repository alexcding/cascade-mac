//! macOS benchmark only. Keep Rune's dependency graph and process separate from GPUI.
use rune::{
    App, AppHandle, AppSpec, Color, Cx, El, GrowthSpec, ScrollSpec, TextStyle, Tx, col, row, text,
};
use rune_kit::{Markdown, MarkdownStyle};
use std::{
    borrow::Cow,
    sync::mpsc::{self, Receiver, Sender},
    thread,
    time::{Duration, Instant},
};

#[path = "../../mac/workload.rs"]
mod workload;
use workload::*;

struct Message {
    user: bool,
    text: String,
}

struct Chat {
    messages: Vec<Message>,
    keys: Vec<String>,
    generation: usize,
    live: bool,
    style: MarkdownStyle,
    scroll: Option<usize>,
    scroll_done: Option<Sender<()>>,
    first_row: usize,
}

const BODY: TextStyle = TextStyle::new(14., 400.).lh(22.75);
// GPUI’s 920 × 760 window includes the 22-point title bar. Rune takes content size.
const SIZE: (f32, f32) = (920., 738.);

impl Chat {
    fn new() -> Self {
        Self {
            messages: vec![],
            keys: vec![],
            generation: 0,
            live: false,
            scroll: None,
            scroll_done: None,
            first_row: 0,
            style: MarkdownStyle::neutral(false)
                .body_font(BODY)
                .code_block_font(TextStyle::new(12., 400.).mono().lh(18.)),
        }
    }
    fn load(&mut self, messages: Vec<Message>, live: bool) {
        self.generation += 1;
        self.keys = (0..messages.len()).map(|i| format!("m{i}")).collect();
        self.messages = messages;
        self.live = live;
    }
    fn message(&self, i: usize) -> El {
        let m = &self.messages[i];
        let live = self.live && i + 1 == self.messages.len();
        rune::memo(
            self.keys[i].as_str(),
            (self.generation, m.text.len()),
            || {
                if m.user {
                    row().w_full().justify_end().pb(39.5 * 0.875).child(
                        col()
                            .radius(19.25)
                            .px(14.)
                            .py(8.75)
                            .fill(Color::BLACK.alpha(0.06))
                            .child(text(m.text.as_str()).font(BODY).color(Color::BLACK)),
                    )
                } else {
                    let md = Markdown::new(m.text.as_str()).streaming(live);
                    let md = if live { md.reveal(0.18) } else { md };
                    col()
                        .w_full()
                        .pt(1.75)
                        .pb(22.75)
                        .child(md.render(&self.style))
                }
            },
        )
    }
}

fn view(s: &Chat, _: &mut Cx<Chat>) -> El {
    col()
        .key("chat")
        .w_full()
        .h_full()
        .fill(Color::WHITE)
        .scroll(ScrollSpec { stick_bottom: true })
        .child(
            col()
                .key("rows")
                .w_full()
                .px((SIZE.0 - 810.) / 2.)
                .growth(GrowthSpec::default())
                .virtual_rows(
                    s.keys.len(),
                    280.,
                    |s: &Chat, i| Cow::Borrowed(&s.keys[i]),
                    Chat::message,
                )
                .virtual_rows_version(s.generation)
                .on_visible_rows(|s: &mut Chat, rows| {
                    s.first_row = rows.start;
                    false
                }),
        )
}

// One 40-point step per display tick. No timer or animation while idle.
fn poll(s: &mut Chat, _: f64, tx: &mut Tx) -> bool {
    if let Some(i) = s.scroll {
        // A step clamped at the bottom need not present a new frame. Signal
        // completion on the following tick even if the final paint was skipped.
        if i == STEPS {
            s.scroll = None;
            let _ = s.scroll_done.take().unwrap().send(());
            return false;
        }
        tx.scroll_by_f64("chat", None, Some(-f64::from(delta(i))));
        s.scroll = Some(i + 1);
        tx.wake_after(Duration::ZERO);
    }
    false
}

struct Paint {
    at: Instant,
    generation: usize,
    step: Option<usize>,
    first_row: usize,
    bottom: bool,
    bytes: usize,
}

fn run(app: AppHandle<Chat>, frames: Receiver<Paint>) {
    let turns = std::env::var("TURNS")
        .ok()
        .map(|n| n.parse::<usize>().expect("TURNS"));
    let sleep = |ms| thread::sleep(Duration::from_millis(ms));
    let wait = || {
        frames
            .recv_timeout(Duration::from_secs(5))
            .expect("no frame drawn")
    };
    sleep(1500);
    mem("empty");
    app.update(move |s, _| s.load(msgs(turns.unwrap_or(60), true), true));
    sleep(2000);
    mem("loaded");
    let chunks = chunks();
    let size = chunks.iter().map(String::len).sum::<usize>();
    frames.try_iter().for_each(drop);
    let phase = Phase::start();
    let start = Instant::now();
    for (i, t) in chunks.into_iter().enumerate() {
        app.update(move |s, _| s.messages.last_mut().unwrap().text.push_str(&t));
        thread::sleep((INTERVAL * (i as u32 + 1)).saturating_sub(start.elapsed()));
    }
    let stream: Vec<_> = frames.try_iter().collect();
    let last = stream.last().expect("stream never painted");
    phase.end(
        "stream",
        &[],
        &stream.iter().map(|f| f.at).collect::<Vec<_>>(),
    );
    println!(
        "   following end: {} ({} of {size} bytes)",
        last.bottom, last.bytes
    );
    assert_eq!(last.bytes, size);
    mem("streamed");
    app.update(move |s, _| s.load(msgs(turns.unwrap_or(60), false), false));
    sleep(1000);
    let initial = frames.try_iter().last().expect("no loaded chat");
    assert_eq!(initial.generation, 2);
    let (done, finished) = mpsc::channel();
    let phase = Phase::start();
    app.update(move |s, tx| {
        s.scroll = Some(0);
        s.scroll_done = Some(done);
        tx.wake_after(Duration::ZERO);
    });
    finished
        .recv_timeout(Duration::from_secs(40))
        .expect("scroll stalled");
    let scroll: Vec<_> = frames.try_iter().collect();
    let last = scroll.last().expect("no scroll frames");
    let low = scroll.iter().map(|p| p.first_row).min().unwrap();
    phase.end(
        "scroll",
        &[],
        &scroll.iter().map(|f| f.at).collect::<Vec<_>>(),
    );
    println!(
        "   rows top start {} highest {low} end {} last painted step {:?}",
        initial.first_row, last.first_row, last.step
    );
    assert!(initial.first_row > low, "scroll stayed still");
    mem("scrolled");
    if turns.is_some() {
        return;
    }
    let mut switches = vec![];
    for i in 0..20 {
        let t = Instant::now();
        app.update(move |s, _| {
            s.scroll = None;
            s.load(switched(i), false);
        });
        loop {
            let f = wait();
            if f.generation == 3 + i {
                switches.push((f.at - t).as_secs_f64() * 1e3);
                break;
            }
        }
        sleep(200);
    }
    switches.sort_by(f64::total_cmp);
    println!(
        "switch ms (first paint) p50 {:.1} max {:.1}",
        switches[10], switches[19]
    );
    mem("switched");
    sleep(1000);
    frames.try_iter().for_each(drop);
    let phase = Phase::start();
    sleep(4000);
    phase.end(
        "idle",
        &[],
        &frames.try_iter().map(|f| f.at).collect::<Vec<_>>(),
    );
    mem("idle");
}

fn main() {
    let spec = AppSpec::new("Rune chat benchmark", SIZE, Chat::new, view);
    #[cfg(feature = "snapshots")]
    if std::env::args().len() > 1 {
        spec.with_init(|| {
            let mut s = Chat::new();
            s.load(msgs(60, false), false);
            s
        })
        .run();
        return;
    }
    let app = App::new(AppSpec {
        poll: Some(poll),
        ..spec
    });
    let handle = app.handle();
    let (send, recv) = mpsc::channel();
    let mut recv = Some(recv);
    let mut first = true;
    app.on_frame_drawn(move |rt| {
        if first {
            println!("viewport {:?} scale {}", rt.viewport(), rt.env().scale);
            first = false;
        }
        let s = &rt.state;
        let _ = send.send(Paint {
            at: Instant::now(),
            generation: s.generation,
            step: s.scroll,
            first_row: s.first_row,
            bottom: rt.scroll_at_bottom("chat").unwrap_or(false),
            bytes: s.messages.last().map_or(0, |m| m.text.len()),
        });
    })
    .on_ready(move |_| {
        if let Some(recv) = recv.take() {
            // Leave the center of the desktop free. A covered window stops drawing.
            handle.set_position((80, 100));
            let handle = handle.clone();
            thread::spawn(move || {
                let success =
                    std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| run(handle, recv)))
                        .is_ok();
                std::process::exit(if success { 0 } else { 1 });
            });
        }
    })
    .run();
}
