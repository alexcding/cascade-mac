extern crate gpui_kit as gpui;
#[path = "shot.rs"]
mod shot;
use cascade_chat_view::*;
use gpui_kit::*;
use std::{cell::RefCell, rc::Rc, time::{Duration, Instant}};

const REPLY: &str = "Here is **a detailed answer** with `inline code`, a [link](https://alma.now) and more prose so the paragraph wraps across several lines in the chat column.\n\n1. First item with some words\n2. Second item\n3. Third item\n\n| Name | Value |\n|---|---|\n| alpha | 1 |\n| beta | 2 |\n\n```go\nfunc main() {\n\tfor i := 0; i < 10; i++ {\n\t\tfmt.Println(i)\n\t}\n}\n```\n\nAnd a closing paragraph.";

struct Host { chat: Entity<Chat>, ticks: Vec<Instant>, paints: Rc<RefCell<Vec<Instant>>>, ticking: bool, scroll: Option<usize> }
impl Render for Host {
    fn render(&mut self, _: &mut Window, _: &mut Context<Self>) -> impl IntoElement { div().size_full().child(self.chat.clone()) }
}
fn msgs(turns: usize, live: bool) -> Vec<Message> {
    let mut m: Vec<Message> = (0..turns).flat_map(|i| [Message { user: true, text: format!("Question number {i} about something?") }, Message { user: false, text: REPLY.into() }]).collect();
    if live { m.push(Message { user: true, text: "Stream please".into() }); m.push(Message { user: false, text: String::new() }) }
    m
}
fn tick(e: Entity<Host>, window: &Window) {
    window.on_next_frame(move |window, cx| {
        let mut wheel = None;
        let go = e.update(cx, |h, cx| {
            let now = Instant::now();
            h.ticks.push(now);
            if h.chat.read(cx).paints() > 0 { h.paints.borrow_mut().push(now) }
            if let Some(i) = h.scroll {
                if i < 600 { wheel = Some(if (i / 150) % 2 == 1 { -40. } else { 40. }); h.scroll = Some(i + 1) } else { h.scroll = None }
            }
            h.ticking
        });
        if let Some(dy) = wheel {
            window.dispatch_event(PlatformInput::Scroll(ScrollEvent { position: point(px(460.), px(450.)), delta: ScrollDelta::Pixels(point(px(0.), px(dy))), ..Default::default() }), cx);
        }
        if go { tick(e, window) }
    });
}
fn cpu() -> f64 { unsafe { let mut r: libc::rusage = std::mem::zeroed(); libc::getrusage(0, &mut r); (r.ru_utime.tv_sec + r.ru_stime.tv_sec) as f64 * 1e3 + (r.ru_utime.tv_usec + r.ru_stime.tv_usec) as f64 / 1e3 } }
fn mem(n: &str) { unsafe { let mut r: libc::rusage_info_v4 = std::mem::zeroed(); libc::proc_pid_rusage(libc::getpid(), 4, &mut r as *mut _ as *mut _); println!("mem {n} {} MB", r.ri_phys_footprint >> 20) } }
fn gaps(n: &str, v: &[Instant]) {
    let mut g: Vec<f64> = v.windows(2).map(|w| (w[1] - w[0]).as_secs_f64() * 1e3).collect();
    if g.len() < 5 { println!("   {n}: {}", v.len()); return }
    g.sort_by(f64::total_cmp);
    println!("   {n}: {} p50 {:.1} p95 {:.1} max {:.1} over20 {} over34 {}", v.len(), g[g.len() / 2], g[g.len() * 95 / 100], g[g.len() - 1], g.iter().filter(|x| **x > 20.).count(), g.iter().filter(|x| **x > 34.).count());
}
struct Phase { c: f64, t: Instant }
fn begin(h: &mut Host) -> Phase { h.paints.borrow_mut().clear(); h.ticks.clear(); Phase { c: cpu(), t: Instant::now() } }
fn end(n: &str, p: Phase, h: &Host) { let w = p.t.elapsed().as_secs_f64() * 1e3; let d = cpu() - p.c; println!("{n} wall {:.2}s cpu {:.0}% of a core ({d:.0} ms)", w / 1e3, 100. * d / w); gaps("ticks", &h.ticks); gaps("paints", &h.paints.borrow()); }
fn main() {
    let t0 = Instant::now();
    let turns: usize = std::env::var("TURNS").ok().and_then(|v| v.parse().ok()).unwrap_or(60);
    let long = std::env::var("TURNS").is_ok();
    gpui_kit::application().with_assets(Assets).run(move |cx| {
        gpui_kit::component::init(cx);
        let (p, m) = (Palette::new(false), Metrics::MAC);
        install(&p, &m, cx);
        let slot: Rc<RefCell<Option<Entity<Host>>>> = Default::default();
        let s2 = slot.clone();
        let opts = WindowOptions { window_bounds: Some(WindowBounds::Windowed(Bounds::new(point(px(330.), px(-780.)), size(px(920.), px(760.))))), focus: false, show: true, inactive_frame_interval: None, ..Default::default() };
        let win = gpui_kit::open_window(opts, cx, move |_, cx| {
            let e = cx.new(|cx| Host { chat: cx.new(|_| Chat::new(p, m, Scroll::Own)), ticks: vec![], paints: Default::default(), ticking: false, scroll: None });
            *s2.borrow_mut() = Some(e.clone());
            e
        });
        cx.spawn(async move |cx| {
            let (win, _) = win.await.expect("window");
            let e = slot.borrow().clone().unwrap();
            let chat = e.read_with(cx, |h, _| h.chat.clone());
            let sleep = |ms: u64, cx: &AsyncApp| cx.background_executor().timer(Duration::from_millis(ms));
            println!("window {:.0} ms", t0.elapsed().as_secs_f64() * 1e3);
            sleep(1500, cx).await; mem("empty");
            chat.update(cx, |c, cx| c.load(msgs(turns, true), true, true, cx));
            sleep(2000, cx).await; mem("loaded");
            let words: Vec<&str> = REPLY_X4.with(|r| r.split_inclusive(' ').collect());
            win.update(cx, |_, w, cx| { e.update(cx, |h, _| h.ticking = true); tick(e.clone(), w) }).unwrap();
            let p = e.update(cx, |h, _| begin(h));
            let st = Instant::now();
            for i in 0..200usize {
                let t = format!("{}{}", words[2 * i % words.len()], words[(2 * i + 1) % words.len()]);
                chat.update(cx, |c, cx| c.append(&t, cx));
                if i == std::env::var("AT").ok().and_then(|v| v.parse().ok()).unwrap_or(52) && let Ok(out) = std::env::var("SHOT") { cx.update(|_| { shot::save(&out); }); std::process::exit(0) }
                let due = Duration::from_millis(30 * (i as u64 + 1));
                if let Some(d) = due.checked_sub(st.elapsed()) { cx.background_executor().timer(d).await }
            }
            e.read_with(cx, |h, cx| { end("stream", p, h); println!("   following end: {}", h.chat.read(cx).following()) });
            chat.update(cx, |c, cx| { c.finish(cx); c.load(msgs(turns, false), false, true, cx) }); sleep(1000, cx).await;
            let p = e.update(cx, |h, _| { h.scroll = Some(0); begin(h) });
            let a = chat.read_with(cx, |c, _| c.first_row());
            let mut lo = a;
            while e.read_with(cx, |h, _| h.scroll.is_some()) { sleep(20, cx).await; lo = lo.min(chat.read_with(cx, |c, _| c.first_row())); }
            e.update(cx, |h, cx| { end("scroll", p, h); println!("   rows top start {a} highest {lo} end {}", h.chat.read(cx).first_row()); h.ticking = false });
            mem("scrolled");
            if long { std::process::exit(0) }
            let mut sw = vec![];
            for _ in 0..20 {
                let t = Instant::now();
                chat.update(cx, |c, cx| { c.paints(); c.load(msgs(30, false), false, true, cx) });
                // Until its first frame is drawn.
                loop { sleep(1, cx).await; if chat.read_with(cx, |c, _| c.paints()) > 0 || t.elapsed().as_millis() > 500 { break } }
                sw.push(t.elapsed().as_secs_f64() * 1e3);
                sleep(200, cx).await;
            }
            sw.sort_by(f64::total_cmp);
            println!("switch ms (first paint) p50 {:.1} max {:.1}", sw[10], sw[19]);
            mem("switched");
            sleep(1000, cx).await;
            let p = e.update(cx, |h, _| begin(h)); sleep(4000, cx).await; e.read_with(cx, |h, _| end("idle", p, h));
            std::process::exit(0)
        }).detach();
    });
}
thread_local! { static REPLY_X4: &'static str = Box::leak(format!("{REPLY}\n\n").repeat(4).into_boxed_str()); }
