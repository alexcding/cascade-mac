extern crate gpui_kit as gpui;
mod shot;
use gpui_kit::*;
use cascade_chat_view::*;
use std::time::Duration;

fn main() {
    let env = |k: &str| std::env::var(k).ok();
    let num = |k: &str, d: f32| env(k).and_then(|v| v.parse().ok()).unwrap_or(d);
    let (w, h, dark, out) = (num("W", 620.), num("H", 1240.), env("DARK").is_some(), env("OUT"));
    let (x, y, top) = (num("X", 316.), num("Y", -770.), num("TOP", 97.));
    let (m, scroll) = if env("PHONE").is_some() { (Metrics::PHONE, Scroll::Host) } else { (Metrics::MAC, Scroll::Own) };
    let wait = num("WAIT", 1800.) as u64;
    let stream = env("STREAM").is_some();
    let folder = env("FOLDER");
    let text = std::fs::read_to_string(env("MD").expect("MD")).unwrap();
    gpui_kit::application().with_assets(Assets).run(move |cx| {
        gpui_kit::component::init(cx);
        let p = Palette::new(dark);
        install(&p, &m, cx);
        let opts = WindowOptions { window_bounds: Some(WindowBounds::Windowed(Bounds::new(point(px(x), px(y)), size(px(w), px(h))))), titlebar: None, focus: false, show: true, inactive_frame_interval: None, ..Default::default() };
        gpui_kit::open_window(opts, cx, move |_, cx| cx.new(|cx| {
            let mut chat = Chat::new(p, m, scroll);
            chat.folder = folder.clone().map(Into::into);
            let ask = Message { user: true, text: "Show me **everything** with `code` please".into() };
            // STREAM=1 writes it a few letters at a time, as an agent does.
            if stream {
                chat.load(vec![ask, Message { user: false, text: String::new() }], true, true, cx);
                cx.spawn(async move |chat, cx| {
                    let mut rest = text.as_str();
                    while !rest.is_empty() {
                        let cut = rest.char_indices().nth(12).map_or(rest.len(), |(i, _)| i);
                        let (now, then) = rest.split_at(cut);
                        let _ = chat.update(cx, |c, cx| c.append(now, cx));
                        rest = then;
                        cx.background_executor().timer(Duration::from_millis(16)).await;
                    }
                    let _ = chat.update(cx, |c, cx| c.finish(cx));
                }).detach();
                return chat;
            }
            chat.load(vec![ask, Message { user: false, text }], false, true, cx);
            chat.to_top(97. - top, cx);
            chat
        })).detach_and_log_err(cx);
        if let Some(out) = out {
            cx.spawn(async move |cx| {
                cx.background_executor().timer(Duration::from_millis(wait)).await;
                cx.update(|cx| { println!("saved {}", shot::save(&out)); cx.quit(); });
            }).detach();
        }
    });
}
