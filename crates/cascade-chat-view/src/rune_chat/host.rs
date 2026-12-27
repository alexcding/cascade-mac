//! The main-thread bridge to a CAMetalLayer owned by AppKit or UIKit.
use super::*;
use rail::Touch;
use rune::{Runtime, TouchSelectionHandle, embed::LayerHost};
use std::{ffi::c_void, sync::Arc, time::Instant};

pub struct Surface {
    state: Option<Chat>,
    wake: Arc<dyn Fn() + Send + Sync>,
    host: Option<LayerHost<Chat>>,
    scale: f32,
    land: bool,
    landed: Instant,
    holding: bool,
    near: bool,
    near_top: Option<String>,
    settled: bool,
    held: Option<(String, f32)>,
    tick: Instant,
    rail_busy: bool,
}
impl Surface {
    pub fn new(m: Metrics, tell: impl Fn(u8, &str) + Send + Sync + 'static) -> Self {
        let tell = Arc::new(tell);
        let notify = tell.clone();
        // Rune may call this from a decoder thread. Both hosts post the
        // request to their main queue, where hidden views can ignore it.
        let wake: Arc<dyn Fn() + Send + Sync> = Arc::new(move || notify(7, ""));
        let mut chat = Chat::new(m, move |what, value| tell(what, value));
        chat.setup_media(wake.clone());
        Self {
            state: Some(chat),
            wake,
            host: None,
            scale: 0.,
            land: true,
            landed: Instant::now(),
            holding: false,
            near: true,
            near_top: None,
            settled: false,
            held: None,
            tick: Instant::now(),
            rail_busy: false,
        }
    }
    fn rt(&self) -> Option<&Runtime<Chat>> {
        self.host.as_ref().map(|h| h.runtime())
    }
    fn state(&self) -> &Chat {
        self.state.as_ref().unwrap_or_else(|| &self.rt().unwrap().state)
    }
    fn edit(&mut self, f: impl FnOnce(&mut Chat)) {
        if let Some(s) = self.state.as_mut() {
            f(s)
        } else if let Some(h) = &mut self.host {
            h.runtime_mut().update(|s, _| f(s))
        }
    }
    pub fn set(&mut self, page: crate::thread::Page, fresh: bool) {
        if fresh {
            self.land = true;
            self.held = None;
            self.near_top = None;
        } else if self.state().metrics.touch {
            self.hold();
        }
        let hold = std::mem::take(&mut self.holding);
        let Some(host) = self.host.as_mut() else {
            self.edit(|s| s.set_page(page, fresh));
            return;
        };
        host.runtime_mut().update(|s, tx| {
            let items = &page.items;
            let sent = !s.metrics.touch
                && !fresh
                && items.iter().filter(|row| row.is_user()).count() > s.rail.marks.len()
                && items
                    .iter()
                    .rev()
                    .find(|row| row.is_user())
                    .is_some_and(|last| s.items.iter().all(|row| row.id != last.id));
            s.set_page(page, fresh);
            if fresh {
                s.over = 0.;
                return;
            }
            if s.metrics.touch {
                return;
            }
            if hold {
                // A newly expanded tool stays under the pointer.
                tx.release_stick_bottom("chat");
                tx.settle();
            } else if sent {
                tx.scroll_to_bottom("chat");
            } else if self.near {
                if self.landed.elapsed().as_secs_f32() < 0.6 {
                    tx.settle();
                    tx.scroll_to_bottom_instant("chat");
                } else {
                    tx.grow_visible_tail("rows");
                }
            }
        });
    }
    pub fn folder(&mut self, folder: &str) {
        if self.state().folder != folder {
            self.edit(|s| {
                s.folder = folder.to_owned();
                s.invalidate()
            })
        }
    }
    pub fn look(&mut self, dark: bool, surface: u32, body: f32) {
        if (self.state().dark, self.state().surface, self.state().metrics.body) != (dark, surface, body) {
            self.edit(|s| s.configure(s.size, dark, surface, body));
        }
    }
    pub fn cover(&mut self, top: f32, bottom: f32) {
        self.edit(|s| {
            s.covered = (top, bottom);
            s.rail.cover(top, bottom)
        });
    }
    pub fn detach(&mut self) {
        if let Some(host) = &mut self.host {
            host.detach_surface();
            host.trim_memory(true);
        }
    }
    /// # Safety
    /// The caller keeps the layer alive on the main thread until detach or drop.
    pub unsafe fn frame(&mut self, layer: *mut c_void, size: (f32, f32), scale: f32, dt: f32) -> bool {
        if size.0 <= 0. || size.1 <= 0. || layer.is_null() {
            return false;
        }
        let resize = self.state().size != size || self.scale != scale;
        if resize {
            self.edit(|s| s.configure(size, s.dark, s.surface, s.metrics.body));
            self.scale = scale;
        }
        if let Some(h) = &mut self.host {
            if !h.has_surface() {
                if let Err(e) = unsafe { h.attach_core_animation_layer(layer, size, scale) } {
                    eprintln!("Rune attach: {e}");
                    return true;
                }
            } else if resize {
                h.resize(size, scale)
            }
        } else {
            // Keep the pending state on failure so a later attach can retry.
            let blank = Chat::new(self.state().metrics, |_, _| {});
            let result = unsafe {
                LayerHost::from_core_animation_layer(
                    layer,
                    &spec(),
                    blank,
                    size,
                    scale,
                    self.state().dark,
                    self.wake.clone(),
                )
            };
            match result {
                Ok(mut host) => {
                    #[cfg(target_os = "macos")]
                    host.runtime_mut().set_font_smoothing(crate::MAC_FONT_SMOOTHING);
                    host.runtime_mut().update(|s, _| *s = self.state.take().unwrap());
                    self.host = Some(host);
                }
                Err(e) => {
                    eprintln!("Rune layer: {e}");
                    return false;
                }
            }
        }
        let host = self.host.as_mut().unwrap();
        let rt = host.runtime_mut();
        rt.set_system_dark(rt.state.dark);
        rt.update_if(|s, _| s.poll_media());
        let clock = rt.state.moving && self.tick.elapsed() >= crate::item::sheen::STEP;
        if clock {
            self.tick = Instant::now()
        }
        if rt
            .state
            .copied
            .as_ref()
            .is_some_and(|(_, at)| at.elapsed().as_millis() >= 1200)
        {
            rt.update(|s, _| {
                s.copied = None;
                s.invalidate()
            });
        }
        let mut busy = rt.state.copied.is_some();
        if rt.state.rail.shown() || clock {
            rt.update_if(|s, _| {
                if clock {
                    s.step = (s.step + 1) % crate::item::sheen::STEPS;
                }
                busy |= s.rail.step(dt.clamp(0., 0.05) as f64);
                clock || busy || self.rail_busy
            });
        }
        self.rail_busy = busy;
        if self.land {
            rt.update(|_, tx| {
                tx.settle();
                tx.clear_text_selection();
                tx.scroll_to_bottom_instant("chat")
            });
            self.land = false;
            self.landed = Instant::now();
        }
        let mut frame = host.frame();
        // The AppKit test clock can advance even when the window server
        // withholds Metal drawables. Keep the real selection and scrolling
        // state running in those tests without changing the display clock.
        #[cfg(target_os = "macos")]
        if !frame.drew && dt > 0. {
            static MANUAL_CLOCK: std::sync::LazyLock<bool> =
                std::sync::LazyLock::new(|| std::env::var("CASCADE_CHAT_CLOCK").as_deref() == Ok("1"));
            if *MANUAL_CLOCK {
                host.runtime_mut().step_headless(dt as f64);
            }
        }
        if !self.holding
            && let Some((key, y)) = self.held.take()
            && let Some((now, _)) = host.runtime().presented(&key)
        {
            let delta = now[1] - y;
            if delta.abs() > 0.25 {
                let target = offset(host.runtime()) + delta;
                host.runtime_mut().update(|_, tx| tx.scroll_to_y("chat", target));
                frame = host.frame();
            }
        }
        let rt = host.runtime();
        if rt.state.metrics.touch {
            let mut range = rt.state.items.len()..0;
            for (i, k) in rt.state.keys.iter().enumerate().skip(rt.state.before) {
                if let Some((r, _)) = rt.presented(k)
                    && r[1] + r[3] > rt.state.covered.0
                    && r[1] < size.1 - rt.state.covered.1
                {
                    range.start = range.start.min(i);
                    range.end = i + 1;
                }
            }
            if !range.is_empty() && rt.state.rail.shown() {
                host.runtime_mut().update_if(|s, _| {
                    let changed = s.rail.read(range);
                    busy |= changed;
                    changed
                });
            }
        } else {
            let near = rt.scroll_pinned("chat") == Some(true)
                || rt.scroll_max_f64("chat").unwrap_or_default().1 - offset(rt) as f64 <= 48.;
            // Rune lays out Markdown synchronously. Wait for the first
            // nonempty frame before replacing the previous chat.
            if !self.settled && frame.drew && !rt.state.items.is_empty() && rt.state.rail.placed() {
                self.settled = true;
                (rt.state.tell)(9, "");
            }
            // A prepend changes the first key. Ask again if the newly loaded
            // page is still within two viewports of the reader.
            let first = rt.state.keys.first().filter(|_| offset(rt) < 2. * size.1);
            if first != self.near_top.as_ref() {
                self.near_top = first.cloned();
                if first.is_some() {
                    (rt.state.tell)(8, "");
                }
            }
            if near != self.near {
                self.near = near;
                (rt.state.tell)(3, if near { "1" } else { "0" })
            }
        }
        busy || frame.animating || frame.wake_after_secs.is_some() || self.state().moving
    }
    pub fn end(&mut self, instant: bool) {
        if instant {
            self.land = true
        } else if let Some(h) = &mut self.host {
            h.runtime_mut().update(|_, tx| tx.scroll_to_bottom("chat"))
        }
    }
    pub fn hold(&mut self) {
        self.holding = true;
        let Some(rt) = self.rt() else { return };
        self.held = rt.state.keys.iter().skip(rt.state.before).find_map(|key| {
            let (r, _) = rt.presented(key)?;
            (r[1] + r[3] > rt.state.covered.0).then(|| (key.clone(), r[1]))
        });
    }
    pub fn content(&self) -> f32 {
        self.rt().and_then(|rt| rt.presented("rows")).map_or(0., |(r, _)| r[3])
    }
    pub fn offset(&self) -> f32 {
        self.rt().map_or(0., offset)
    }
    pub fn scroll(&mut self, y: f32, over: f32) {
        if let Some(h) = &mut self.host {
            h.runtime_mut().update(|s, tx| {
                s.over = over;
                tx.scroll_to_y("chat", y)
            })
        }
    }
    pub fn more(&mut self, all: bool) -> f32 {
        if self.state().before == 0 {
            return -1.;
        }
        let was = self.content();
        self.edit(|s| s.before = if all { 0 } else { s.more_start(s.before, 4.) });
        if let Some(h) = &mut self.host {
            h.frame();
        }
        (self.content() - was).max(0.)
    }
    pub fn strip(&self) -> Option<[f32; 4]> {
        self.state().rail.rect()
    }
    pub fn rail_touch(&mut self, phase: Touch, x: f32, y: f32) -> (f32, Option<usize>) {
        let mut to = -1.;
        if let Some(h) = &mut self.host {
            let mut row = None;
            h.runtime_mut().update(|s, tx| {
                if let Some(i) = s.rail.touch(phase, x, y) {
                    let key = s.keys[s.rail.marks[i].row].clone();
                    let at = s.covered.0 + (s.size.1 - s.covered.0 - s.covered.1) * rail::k::LANDS;
                    if s.metrics.touch {
                        row = Some((key, at))
                    } else {
                        tx.scroll_key_to(key, at)
                    }
                }
            });
            if let Some((k, at)) = row
                && let Some((r, _)) = h.runtime().presented(&k)
            {
                to = (offset(h.runtime()) + r[1] - at).max(0.)
            }
        }
        (to, self.state().rail.pick())
    }
    pub fn pointer(&mut self, phase: u8, x: f32, y: f32, dx: f32, dy: f32) {
        let rail = &self.state().rail;
        let inside = rail
            .rect()
            .is_some_and(|[_, t, w, h]| x >= 0. && x < w && y >= t && y <= t + h);
        if (inside && phase == 0) || (rail.dragged && phase <= 2) {
            self.rail_touch([Touch::Began, Touch::Moved, Touch::Ended][phase as usize], x, y);
            return;
        }
        if let Some(h) = &mut self.host {
            let rt = h.runtime_mut();
            match phase {
                0 => rt.pointer_down(x, y),
                1 => {
                    if inside || rt.state.rail.pick().is_some() {
                        rt.update(|s, _| if inside { s.rail.hover(y) } else { s.rail.let_go() })
                    }
                    rt.pointer_move(x, y)
                }
                2 => rt.pointer_up(x, y),
                3 => {
                    rt.pointer_leave();
                    rt.update(|s, _| s.rail.let_go())
                }
                _ => {
                    let mut used = false;
                    if inside {
                        rt.update(|s, _| {
                            s.rail.hover(y);
                            used = s.rail.wheel(dy)
                        })
                    }
                    if !used {
                        rt.wheel_xy(x, y, dx, dy)
                    }
                }
            }
        }
    }
    pub fn selected(&self) -> Option<String> {
        self.rt()?.selected_text().filter(|v| !v.is_empty())
    }
    pub fn copy(&self, take: bool) -> bool {
        let Some(v) = self.selected() else { return false };
        if take {
            (self.state().tell)(4, v.trim())
        }
        true
    }
    pub fn select(&mut self, phase: u8, x: f32, y: f32) -> bool {
        let Some(h) = &mut self.host else { return false };
        let rt = h.runtime_mut();
        match phase {
            0 => {
                rt.pointer_move(x, y);
                rt.pointer_down(x, y);
                rt.pointer_up(x, y);
                rt.pointer_down(x, y);
                if rt.selected_text().is_none() {
                    rt.pointer_up(x, y)
                }
            }
            1 => rt.pointer_move(x, y),
            _ => rt.pointer_up(x, y),
        }
        h.frame();
        self.selected().is_some()
    }
    pub fn selection(&self) -> Option<[f32; 4]> {
        let [l, t, r, b] = self.rt()?.touch_selection_snapshot()?.content_rect;
        (r > l && b > t).then_some([l, t, r - l, b - t])
    }
    pub fn handle(&self, x: f32, y: f32) -> i32 {
        let Some(sel) = self.rt().and_then(|rt| rt.touch_selection_snapshot()) else {
            return -1;
        };
        let d = |a: f32, b: f32| (x - a).hypot(y - b);
        let start = d(sel.start.x, sel.start.top);
        let end = sel.end.map_or(f32::MAX, |a| d(a.x, a.bottom));
        if start.min(end) > 24. {
            -1
        } else {
            i32::from(end < start)
        }
    }
    pub fn drag(&mut self, phase: u8, end: bool, x: f32, y: f32) {
        if let Some(h) = &mut self.host {
            let rt = h.runtime_mut();
            match phase {
                0 => {
                    rt.touch_handle_grab(
                        if end {
                            TouchSelectionHandle::End
                        } else {
                            TouchSelectionHandle::Start
                        },
                        x,
                        y,
                    );
                }
                1 => {
                    rt.touch_handle_drag(x, y);
                }
                _ => rt.touch_handle_release(),
            }
        }
    }
    pub fn select_all(&mut self, all: bool) {
        if let Some(h) = &mut self.host {
            h.runtime_mut().update(|_, tx| {
                if all {
                    tx.select_all_text("rows")
                } else {
                    tx.clear_text_selection()
                }
            });
            h.frame();
        }
    }
}
fn offset(rt: &Runtime<Chat>) -> f32 {
    rt.scroll_offset_f64("chat").unwrap_or_default().1 as f32
}
