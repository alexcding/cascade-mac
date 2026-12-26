//! The Changes diff in a window of its own. `PATCH=a.patch OUT=out.png diff-page` pictures it; `DARK=1`, `W=`, `H=` and `SIZE=` say how.
//! `NEXT=b.patch` is read over it as a refresh, `REVEAL=n` goes to a file, `WHEEL=points` turns the wheel, `AT=x,y` puts the pointer
//! there and `CLICK=x,y` clicks. What it tells the app is printed.
extern crate gpui_kit as gpui;
mod shot;
use cascade_chat_view::{Assets, Metrics, Palette, diff::*, install};
use gpui_kit::*;
use std::time::Duration;

fn main() {
    let env = |k: &str| std::env::var(k).ok();
    let num = |k: &str, d: f32| env(k).and_then(|v| v.parse().ok()).unwrap_or(d);
    let place = |k: &str| env(k).and_then(|v| { let (x, y) = v.split_once(',')?; Some(point(px(x.parse().ok()?), px(y.parse().ok()?))) });
    let snapshot = |k: &str, revision: &str| env(k).map(|file| {
        let labels = serde_json::json!({ "openFile": "Open File", "binary": "Binary file", "large": "Diff too large to display.", "discard": "Discard", "untracked": "Untracked files",
            "moreUntracked": "More untracked files", "empty": "No uncommitted changes", "moreFiles": "More files (diff truncated)" });
        let untracked = env("UNTRACKED").map(|v| v.split(',').map(str::to_string).collect::<Vec<_>>()).unwrap_or_default();
        serde_json::json!({ "diff": std::fs::read_to_string(file).unwrap(), "untracked": untracked, "revision": revision, "labels": labels }).to_string()
    });
    let (first, next) = (snapshot("PATCH", "r1").expect("PATCH"), snapshot("NEXT", "r2"));
    let (w, h, dark, size) = (num("W", 620.), num("H", 760.), env("DARK").is_some(), num("SIZE", 12.));
    let (reveal, wheel, at, click, out) = (env("REVEAL").and_then(|v| v.parse().ok()), num("WHEEL", 0.), place("AT"), place("CLICK"), env("OUT"));
    gpui_kit::application().with_assets(Assets).run(move |cx| {
        gpui_kit::component::init(cx);
        let palette = Palette { surface: rgb(if dark { 0x1e1e1e } else { 0xffffff }).into(), ..Palette::new(dark) };
        install(&palette, &Metrics::MAC, cx);
        // Above the others: one that is covered is not drawn again.
        let options = WindowOptions { kind: WindowKind::PopUp, titlebar: None, ..shot::aside(w, h, cx) };
        cx.spawn(async move |cx| {
            let (window, page) = cx.update(|cx| gpui_kit::open_window(options, cx, move |_, cx| cx.new(|cx| DiffPage::new(palette, |said| println!("{said}"), cx)))).await.unwrap();
            let wait = |ms, cx: &AsyncApp| cx.background_executor().timer(Duration::from_millis(ms));
            let show = |json: String, cx: &mut AsyncApp| page.update(cx, |page, cx| page.show(read(json.as_bytes()).unwrap(), cx));
            page.update(cx, |page, cx| page.look(palette, "", size, cx));
            show(first, cx);
            wait(900, cx).await;
            if let Some(index) = reveal { page.update(cx, |page, cx| page.reveal(false, index, cx)); wait(300, cx).await }
            let send = |event: PlatformInput, cx: &mut AsyncApp| _ = window.update(cx, |_, window, cx| window.dispatch_event(event, cx));
            if wheel != 0. { send(PlatformInput::Scroll(ScrollEvent { position: point(px(w / 2.), px(h / 2.)), delta: ScrollDelta::Pixels(point(px(0.), px(-wheel))), ..Default::default() }), cx); wait(500, cx).await }
            if let Some(json) = next { show(json, cx); wait(if std::env::var("SOON").is_ok() { 30 } else { 700 }, cx).await }
            if let Some(position) = at.or(click) { send(PlatformInput::MouseMove(MouseMoveEvent { position, ..Default::default() }), cx); wait(300, cx).await }
            if let Some(position) = click {
                send(PlatformInput::MouseDown(MouseDownEvent { button: MouseButton::Left, position, click_count: 1, ..Default::default() }), cx);
                send(PlatformInput::MouseUp(MouseUpEvent { button: MouseButton::Left, position, click_count: 1, ..Default::default() }), cx);
                wait(300, cx).await
            }
            if let Some(out) = out { println!("pictured {}", cx.update(|_| shot::save(&out))) }
            std::process::exit(0)
        }).detach();
    });
}
fn size2(w: f32, h: f32) -> Size<Pixels> { size(px(w), px(h)) }
