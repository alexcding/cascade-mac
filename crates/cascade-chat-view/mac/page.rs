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
    let bar = num("BAR", 0.) as usize;
    let grab = num("GRAB", 60.);
    let drag = env("DRAG").and_then(|v| v.parse::<f32>().ok());
    // TURNS=n asks n times, PICK=y holds the rail there, JUMP=row goes to a message.
    let (turns, pick, jump) = (num("TURNS", 1.) as usize, env("PICK").and_then(|v| v.parse::<f32>().ok()), env("JUMP").and_then(|v| v.parse::<usize>().ok()));
    // ITEMS=a.json,b.json shows items written as JSON, each a moment after the last, in place of MD.
    let items: Vec<String> = env("ITEMS").into_iter().flat_map(|v| v.split(',').map(|f| std::fs::read_to_string(f).unwrap()).collect::<Vec<_>>()).collect();
    // THREAD=file shows a thread as the app does; UP=1 turns the wheel up to its top and prints where the scroll bar's knob goes, and where the rows alone would have it.
    let (thread, up) = (env("THREAD").map(|f| std::fs::read_to_string(f).unwrap()), num("UP", 0.));
    let text = env("MD").map(|f| std::fs::read_to_string(f).unwrap()).unwrap_or_default();
    gpui_kit::application().with_assets(Assets).run(move |cx| {
        gpui_kit::component::init(cx);
        let p = Palette::new(dark);
        install(&p, &m, cx);
        let opts = WindowOptions { window_bounds: Some(WindowBounds::Windowed(Bounds::new(point(px(x), px(y)), size(px(w), px(h))))), titlebar: None, focus: false, show: true, inactive_frame_interval: None, ..Default::default() };
        gpui_kit::open_window(opts, cx, move |window, cx| cx.new(|cx| {
            let handle = window.window_handle();
            let mut chat = Chat::new(p, m, scroll);
            chat.folder = folder.clone().map(Into::into);
            if let Some(thread) = &thread {
                let mut output = Output::default();
                output.read(thread);
                chat.set(output.items(|_| "10:00".into()), true, cx);
                if up > 0. {
                    cx.spawn(async move |chat, cx| {
                        cx.background_executor().timer(Duration::from_millis(700)).await;
                        for n in 0..4000 {
                            let wheel = ScrollEvent { position: point(px(w / 2.), px(h / 2.)), delta: ScrollDelta::Pixels(point(px(0.), px(40. * up))), ..Default::default() };
                            let _ = handle.update(cx, |_, window, cx| window.dispatch_event(PlatformInput::Scroll(wheel), cx));
                            cx.background_executor().timer(Duration::from_millis(9)).await;
                            let Ok((row, y, (knob, rows))) = chat.update(cx, |c: &mut Chat, _| (c.first_row(), c.offset(), c.knob_at())) else { return };
                            println!("{n} row {row} y {y:.0} knob {knob:.4} rows {rows:.4}");
                            if y <= 0. { break }
                        }
                        cx.update(|cx| cx.quit());
                    }).detach();
                }
                return chat;
            }
            if !items.is_empty() {
                cx.spawn(async move |chat, cx| for (i, json) in items.into_iter().enumerate() {
                    let _ = chat.update(cx, |c: &mut Chat, cx| c.set(Item::list(&json), i == 0, cx));
                    cx.background_executor().timer(Duration::from_millis(400)).await;
                }).detach();
                return chat;
            }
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
            let more = (1..turns).flat_map(|i| [Message { user: true, text: format!("Question {}: how does the part about number {i} work, and what would you change in it if it had to last?", i + 1) }, Message { user: false, text: text.clone() }]);
            chat.load([ask, Message { user: false, text: text.clone() }].into_iter().chain(more).collect(), false, true, cx);
            if turns == 1 { chat.to_top(97. - top, cx) }
            // BAR=1 turns the wheel, so the scroll bar shows; BAR=2 puts the pointer on it too; BAR=3 drags it to the page's middle from GRAB points over the foot, and prints where it goes.
            if bar > 0 {
                cx.spawn(async move |chat, cx| {
                    let at = |x: f32, y: f32| point(px(x), px(y));
                    let send = |e: PlatformInput, cx: &mut AsyncApp| _ = handle.update(cx, |_, window, cx| window.dispatch_event(e, cx));
                    let mv = |x: f32, y: f32, held: bool| PlatformInput::MouseMove(MouseMoveEvent { position: at(x, y), pressed_button: held.then_some(MouseButton::Left), ..Default::default() });
                    let pause = |ms: u64, cx: &AsyncApp| cx.background_executor().timer(Duration::from_millis(ms));
                    pause(wait - 900, cx).await;
                    send(mv(w / 2., h / 2., false), cx);
                    for _ in 0..4 { send(PlatformInput::Scroll(ScrollEvent { position: at(w / 2., h / 2.), delta: ScrollDelta::Pixels(point(px(0.), px(20.))), ..Default::default() }), cx); pause(30, cx).await; }
                    if bar > 1 { for i in 0..4 { send(mv(w - 18. + i as f32 * 4., h - 60., false), cx); pause(30, cx).await; } }
                    if bar > 2 {
                        send(PlatformInput::MouseDown(MouseDownEvent { position: at(w - 6., h - grab), button: MouseButton::Left, click_count: 1, ..Default::default() }), cx);
                        for i in 1..=10 {
                            let y = h - grab - (h / 2. - grab) * i as f32 / 10.;
                            send(mv(w - 6., y, true), cx); pause(40, cx).await;
                            let _ = chat.update(cx, |c: &mut Chat, _| println!("pointer {:.3} knob {:.3} rows {:.3}", y / h, c.knob_at().0, c.knob_at().1));
                        }
                    }
                }).detach();
            }
            if pick.is_some() || jump.is_some() {
                cx.spawn(async move |chat, cx| {
                    cx.background_executor().timer(Duration::from_millis(500)).await;
                    let _ = chat.update(cx, |c, cx| { if let Some(y) = pick { c.rail_hover(Some(y), cx) } if let Some(row) = jump { c.jump(row, cx) } });
                    // DRAG=y presses the rail at PICK, drags to y, well off to the side, and lets go there.
                    if let (Some(from), Some(to)) = (pick, drag) {
                        for step in 0..=11 {
                            let position = point(px(w - 10. - step.min(10) as f32 * 4.), px(from + (to - from) * step.min(10) as f32 / 10.));
                            let left = MouseButton::Left;
                            let _ = handle.update(cx, |_, window, cx| window.dispatch_event(match step {
                                0 => PlatformInput::MouseDown(MouseDownEvent { position, button: left, click_count: 1, ..Default::default() }),
                                11 => PlatformInput::MouseUp(MouseUpEvent { position, button: left, click_count: 1, ..Default::default() }),
                                _ => PlatformInput::MouseMove(MouseMoveEvent { position, pressed_button: Some(left), ..Default::default() }),
                            }, cx));
                            println!("on {:?}", chat.update(cx, |c, _| c.rail_pick()));
                            cx.background_executor().timer(Duration::from_millis(33)).await;
                        }
                    }
                    for _ in 0..12 {
                        cx.background_executor().timer(Duration::from_millis(33)).await;
                        if jump.or(drag.map(|_| 0)).is_some() { let _ = chat.update(cx, |c, _| println!("row {} at {:.1}", c.first_row(), c.offset())); }
                    }
                }).detach();
            }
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
