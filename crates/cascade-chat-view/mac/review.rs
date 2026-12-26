//! A pull request in a window of its own, over a running backend: `BACKEND=http://127.0.0.1:8788 PROJECT=id REPO=owner/name NUMBER=3
//! DO='wait 3000; shot a.png' review-page`. `SUMMARY=1` shows its Summary, else its Changes. `DARK=1`, `W=`, `H=`, `PREFS=` say how. `DO` is a list of `move x,y`, `click x,y`, `right x,y`, `drag x,y x,y`,
//! `wheel points`, `key j`, `type words`, `wait ms` and `shot file`. `READ=1` sends nothing that would change the pull request.
//! `SAMPLE=folder` answers from its `changes.json` and `conversation.json` and asks nobody, and `cost name` prints what was spent since the last one:
//! the main thread's work, the whole program's, and the memory. `fling frames` scrolls so many, and says what each took.
//! `KEEP=folder` keeps every answer there and asks for none twice: each open is several calls of the person's own GitHub allowance.
extern crate gpui_kit as gpui;
mod shot;
use cascade_chat_view::{Assets, Metrics, Palette, install, review::Review};
use gpui_kit::{component::Root, *};
use serde_json::{Value, json};
use std::{io::Write, process::{Command, Stdio}, time::Duration};

fn env(k: &str) -> Option<String> { std::env::var(k).ok() }
/// Milliseconds of work, of this thread or of all.
fn spent(clock: libc::clockid_t) -> f64 { unsafe { let mut t: libc::timespec = std::mem::zeroed(); libc::clock_gettime(clock, &mut t); t.tv_sec as f64 * 1e3 + t.tv_nsec as f64 / 1e6 } }
fn memory() -> u64 { unsafe { let mut r: libc::rusage_info_v4 = std::mem::zeroed(); libc::proc_pid_rusage(libc::getpid(), 4, &mut r as *mut _ as *mut _); r.ri_phys_footprint >> 20 } }
fn ask(method: &str, mut params: Value) -> (bool, Value) {
    if let Some(at) = env("SAMPLE") {
        let kept = std::fs::read(std::path::Path::new(&at).join(format!("{}.json", method.rsplit('.').next().unwrap())));
        return kept.map_or((false, json!("Not in the sample.")), |said| (true, serde_json::from_slice(&said).unwrap()))
    }
    params["projectId"] = json!(env("PROJECT").unwrap());
    params["repository"] = json!(env("REPO").unwrap());
    params["number"] = json!(env("NUMBER").and_then(|n| n.parse::<u64>().ok()).unwrap());
    if env("READ").is_some() && method == "pullRequests.write" { return (false, json!("Only reading.")) }
    let asked = json!({ "method": method, "params": params }).to_string();
    let kept = (method != "pullRequests.write").then(|| kept(&asked)).flatten();
    if let Some(said) = kept.as_ref().and_then(|at| std::fs::read(at).ok()) { return (true, serde_json::from_slice(&said).unwrap()) }
    let mut curl = Command::new("curl").args(["-s", "-X", "POST", "-H", "Content-Type: application/json", "--data-binary", "@-", &format!("{}/api/pull-requests/rpc", env("BACKEND").unwrap())]).stdin(Stdio::piped()).stdout(Stdio::piped()).spawn().unwrap();
    curl.stdin.take().unwrap().write_all(asked.as_bytes()).unwrap();
    let said: Value = serde_json::from_slice(&curl.wait_with_output().unwrap().stdout).unwrap_or(Value::Null);
    match said.get("error") { Some(error) => (false, error.get("message").unwrap_or(error).clone()), None => {
        let said = said.get("result").cloned().unwrap_or(said);
        if let Some(at) = kept { std::fs::write(at, said.to_string()).unwrap() }
        (true, said)
    } }
}
/// Where an answer is kept, or a picture.
fn kept(asked: &str) -> Option<std::path::PathBuf> {
    use std::hash::{Hash, Hasher};
    let mut hash = std::hash::DefaultHasher::new();
    asked.hash(&mut hash);
    Some(std::path::Path::new(&env("KEEP")?).join(format!("{:x}", hash.finish())))
}
fn place(said: &str) -> Point<Pixels> { let (x, y) = said.split_once(',').unwrap(); point(px(x.trim().parse().unwrap()), px(y.trim().parse().unwrap())) }

fn main() {
    let num = |k: &str, d: f32| env(k).and_then(|v| v.parse().ok()).unwrap_or(d);
    let (w, h, dark) = (num("W", 1340.), num("H", 790.), env("DARK").is_some());
    let (tx, rx) = std::sync::mpsc::channel::<Value>();
    gpui_kit::application().with_assets(Assets).run(move |cx| {
        gpui_kit::component::init(cx);
        install(&Palette::new(dark), &Metrics::MAC, cx);
        let options = WindowOptions { kind: WindowKind::PopUp, titlebar: None, ..shot::aside(w, h, cx) };
        cx.spawn(async move |cx| {
            let page = std::rc::Rc::new(std::cell::OnceCell::new());
            let made = page.clone();
            let window = cx.update(|cx| cx.open_window(options, move |window, cx| {
                let review = cx.new(|cx| Review::new(dark, &env("PREFS").unwrap_or_default(), move |said| _ = tx.send(said), window, cx));
                _ = made.set(review.clone());
                cx.new(|cx| Root::new(review, window, cx))
            })).await.unwrap();
            let page = page.get().unwrap().clone();
            // As any window, whose root is free to hear what is sent.
            let window: AnyWindowHandle = window.into();
            page.update(cx, |page, cx| page.show(env("SUMMARY").is_some(), cx));
            let answers = page.clone();
            cx.spawn(async move |cx| loop {
                while let Ok(said) = rx.try_recv() {
                    let page = answers.clone();
                    match said["type"].as_str() {
                        Some("call") => cx.spawn(async move |cx| {
                            println!("ask {} {}", said["method"], said["params"]);
                            let (good, answer) = cx.background_executor().spawn({ let said = said.clone(); async move { ask(said["method"].as_str().unwrap(), said["params"].clone()) } }).await;
                            if !good { println!("no: {answer}") }
                            let text = if good { answer.to_string() } else { answer.as_str().map_or(answer.to_string(), str::to_string) };
                            let from = spent(libc::CLOCK_THREAD_CPUTIME_ID);
                            page.update(cx, |page, cx| page.reply(said["id"].as_u64().unwrap(), good, &text, cx));
                            println!("took {:.1} ms to take {}", spent(libc::CLOCK_THREAD_CPUTIME_ID) - from, said["method"]);
                        }).detach(),
                        Some("picture") => cx.spawn(async move |cx| {
                            let key = said["key"].as_str().unwrap().to_string();
                            let bytes = cx.background_executor().spawn({ let key = key.clone(); async move {
                                if env("SAMPLE").is_some() { return Vec::new() }
                                if said["path"].is_null() {
                                    let kept = kept(&key);
                                    if let Some(bytes) = kept.as_ref().and_then(|at| std::fs::read(at).ok()) { return bytes }
                                    let bytes = Command::new("curl").args(["-sL", said["url"].as_str().unwrap_or(&key)]).output().unwrap().stdout;
                                    if let Some(at) = kept { std::fs::write(at, &bytes).unwrap() }
                                    return bytes
                                }
                                let (_, answer) = ask("pullRequests.blob", json!({ "head": said["head"], "path": said["path"] }));
                                let mut base = Command::new("base64").arg("-d").stdin(Stdio::piped()).stdout(Stdio::piped()).spawn().unwrap();
                                base.stdin.take().unwrap().write_all(answer["base64"].as_str().unwrap_or("").as_bytes()).unwrap();
                                base.wait_with_output().unwrap().stdout
                            } }).await;
                            page.update(cx, |page, cx| page.picture(&key, &bytes, cx));
                        }).detach(),
                        _ => println!("{said}"),
                    }
                }
                cx.background_executor().timer(Duration::from_millis(30)).await;
            }).detach();
            let steps: Vec<String> = env("DO").unwrap_or("wait 4000".into()).split(';').map(str::to_string).collect();
            let mut before = (0., 0.);
            for step in steps {
                let step: &'static str = Box::leak(step.into_boxed_str());
                let (what, rest) = step.trim().split_once(' ').unwrap_or((step.trim(), ""));
                let send = |event: PlatformInput, cx: &mut AsyncApp| _ = window.update(cx, |_, window, cx| window.dispatch_event(event, cx));
                let press = |button: MouseButton, position, cx: &mut AsyncApp| send(PlatformInput::MouseDown(MouseDownEvent { button, position, click_count: 1, ..Default::default() }), cx);
                let lift = |button: MouseButton, position, cx: &mut AsyncApp| send(PlatformInput::MouseUp(MouseUpEvent { button, position, click_count: 1, ..Default::default() }), cx);
                let go = |position, pressed_button, cx: &mut AsyncApp| send(PlatformInput::MouseMove(MouseMoveEvent { position, pressed_button, ..Default::default() }), cx);
                match what {
                    "move" => go(place(rest), None, cx),
                    "click" | "right" => { let (at, button) = (place(rest), if what == "click" { MouseButton::Left } else { MouseButton::Right }); go(at, None, cx); cx.background_executor().timer(Duration::from_millis(60)).await; press(button, at, cx); lift(button, at, cx) }
                    "drag" => {
                        let (from, to) = rest.split_once(' ').unwrap();
                        let (from, to) = (place(from), place(to));
                        go(from, None, cx);
                        cx.background_executor().timer(Duration::from_millis(60)).await;
                        press(MouseButton::Left, from, cx);
                        for n in 1..=10 { let part = n as f32 / 10.; go(point(from.x + (to.x - from.x) * part, from.y + (to.y - from.y) * part), Some(MouseButton::Left), cx); cx.background_executor().timer(Duration::from_millis(20)).await }
                        lift(MouseButton::Left, to, cx)
                    }
                    "wheel" => send(PlatformInput::Scroll(ScrollEvent { position: point(px(w * 0.7), px(h / 2.)), delta: ScrollDelta::Pixels(point(px(0.), px(-rest.parse::<f32>().unwrap()))), ..Default::default() }), cx),
                    "key" => { let key = Keystroke::parse(rest).unwrap(); _ = window.update(cx, |_, window, cx| window.dispatch_keystroke(key, cx)) },
                    "type" => for c in rest.chars() { _ = window.update(cx, |_, window, cx| window.dispatch_keystroke(Keystroke { key: c.to_string(), key_char: Some(c.to_string()), ..Default::default() }, cx)) },
                    "cost" => {
                        let now = (spent(libc::CLOCK_THREAD_CPUTIME_ID), spent(libc::CLOCK_PROCESS_CPUTIME_ID));
                        println!("cost {rest}: main {:.0} ms, all {:.0} ms, {} MB", now.0 - before.0, now.1 - before.1, memory());
                        before = now;
                    }
                    "tab" => page.update(cx, |page, cx| page.show(rest == "summary", cx)),
                    "fling" => {
                        let (frames, mut each) = (rest.parse::<usize>().unwrap(), Vec::new());
                        for n in 0..frames {
                            let from = spent(libc::CLOCK_THREAD_CPUTIME_ID);
                            let by = if n < frames * 3 / 4 { -160. } else { 160. };
                            send(PlatformInput::Scroll(ScrollEvent { position: point(px(w * 0.5), px(h / 2.)), delta: ScrollDelta::Pixels(point(px(0.), px(by))), ..Default::default() }), cx);
                            cx.background_executor().timer(Duration::from_millis(16)).await;
                            each.push(spent(libc::CLOCK_THREAD_CPUTIME_ID) - from);
                        }
                        each.sort_by(f64::total_cmp);
                        println!("fling: a frame {:.1} ms in the middle, {:.1} at p95, {:.1} at most", each[frames / 2], each[frames * 95 / 100], each[frames - 1]);
                    }
                    "wait" => cx.background_executor().timer(Duration::from_millis(rest.parse().unwrap())).await,
                    "shot" => { cx.background_executor().timer(Duration::from_millis(250)).await; println!("pictured {}", cx.update(|_| shot::save(rest))) }
                    _ => {}
                }
                cx.background_executor().timer(Duration::from_millis(120)).await;
            }
            std::process::exit(0)
        }).detach();
    });
}
