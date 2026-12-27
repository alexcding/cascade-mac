//! AppKit owns the layer. A page accepts responses even before its first mount.
use rune::{AppSpec, Cx, El, Runtime, Tx, embed::LayerHost};
use std::{ffi::c_void, sync::Arc};
pub trait Page: Sized + 'static {
    fn blank() -> Self;
    fn dark(&self) -> bool;
    fn view(&self, cx: &mut Cx<Self>) -> El;
    fn changed(&mut self, tx: &mut Tx);
    fn resize(&mut self, _size: (f32, f32)) {}
    fn tick(_rt: &mut Runtime<Self>) {}
    fn after_pointer(_rt: &mut Runtime<Self>, _phase: u8, _x: f32, _y: f32) {}
    fn selection(rt: &Runtime<Self>) -> Option<String> {
        rt.selected_text().filter(|s| !s.is_empty())
    }
}
pub struct Mounted<S: Page> {
    pending: Option<S>,
    edited: bool,
    host: Option<LayerHost<S>>,
    size: (f32, f32),
    scale: f32,
    wake: Arc<dyn Fn() + Send + Sync>,
}
impl<S: Page> Mounted<S> {
    pub fn new(state: S, wake: Arc<dyn Fn() + Send + Sync>) -> Self {
        Self { pending: Some(state), edited: false, host: None, size: (0., 0.), scale: 0., wake }
    }
    pub fn runtime(&mut self) -> Option<&mut Runtime<S>> {
        self.host.as_mut().map(|h| h.runtime_mut())
    }
    pub fn edit(&mut self, f: impl FnOnce(&mut S)) {
        if let Some(s) = &mut self.pending {
            f(s)
        } else if let Some(rt) = self.runtime() {
            rt.update(|s, tx| {
                f(s);
                s.changed(tx)
            })
        }
        self.edited = true;
        (self.wake)()
    }
    pub fn detach(&mut self) {
        if let Some(h) = &mut self.host {
            h.detach_surface();
            h.trim_memory(true);
        }
    }
    pub fn selected(&self) -> Option<String> {
        S::selection(self.host.as_ref()?.runtime())
    }
    /// # Safety
    /// AppKit keeps the layer alive until detach or drop on the main thread.
    pub unsafe fn frame(&mut self, layer: *mut c_void, size: (f32, f32), scale: f32) -> bool {
        if layer.is_null() || size.0 <= 0. || size.1 <= 0. {
            return false;
        }
        let resize = self.size != size || self.scale != scale;
        if let Some(h) = &mut self.host {
            if !h.has_surface() {
                if let Err(e) = unsafe { h.attach_core_animation_layer(layer, size, scale) } {
                    eprintln!("Rune attach: {e}");
                    return false;
                }
            } else if resize {
                h.resize(size, scale)
            }
        } else {
            let spec = AppSpec::new("Cascade", size, S::blank, S::view);
            let dark = self.pending.as_ref().unwrap().dark();
            let mut h = match unsafe {
                LayerHost::from_core_animation_layer(layer, &spec, S::blank(), size, scale, dark, self.wake.clone())
            } {
                Ok(h) => h,
                Err(e) => {
                    eprintln!("Rune layer: {e}");
                    return false;
                }
            };
            h.runtime_mut().set_font_smoothing(crate::MAC_FONT_SMOOTHING);
            h.runtime_mut().update(|s, _| *s = self.pending.take().unwrap());
            self.host = Some(h)
        }
        (self.size, self.scale) = (size, scale);
        let h = self.host.as_mut().unwrap();
        let rt = h.runtime_mut();
        rt.set_system_dark(rt.state.dark());
        if resize {
            rt.update(|s, tx| {
                s.resize(size);
                s.changed(tx)
            })
        }
        S::tick(rt);
        let frame = h.frame();
        if frame.drew {
            self.edited = false;
        }
        frame.animating || frame.wake_after_secs.is_some()
    }
    pub fn pointer(&mut self, phase: u8, x: f32, y: f32, dx: f32, dy: f32) {
        // A refresh can reorder files before the next display-link tick.
        // Hit-test the new snapshot, otherwise a click can fold the old file.
        if matches!(phase, 0 | 5)
            && self.edited
            && let Some(h) = &mut self.host
            && h.has_surface()
        {
            // A covered window may have no drawable. Commit hit regions
            // without requiring a Metal presentation.
            h.runtime_mut().step_headless(0.);
            self.edited = false;
        }
        if let Some(rt) = self.runtime() {
            pointer(rt, phase, x, y, dx, dy)
        }
    }
}
pub fn pointer<S: Page>(rt: &mut Runtime<S>, phase: u8, x: f32, y: f32, dx: f32, dy: f32) {
    match phase {
        0 => {
            rt.pointer_move(x, y);
            rt.pointer_down(x, y)
        }
        1 => rt.pointer_move(x, y),
        2 => rt.pointer_up(x, y),
        3 => rt.pointer_leave(),
        4 => rt.wheel_xy(x, y, dx, dy),
        5 => rt.secondary_down(x, y),
        6 => rt.secondary_up(x, y),
        _ => return,
    }
    S::after_pointer(rt, phase, x, y)
}
