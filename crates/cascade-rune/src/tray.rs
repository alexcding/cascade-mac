//! The status item and the keyboard command open one panel on the existing Rune surface.
use super::*;
use rune::{Tray, TrayEvent, TrayIcon, TraySpec};

/// The three round strokes in MenuBarIcon.svg on its 896-unit canvas.
/// Rasterize once for Rune's RGBA tray API, without loading another image library.
fn icon() -> TrayIcon {
    const SIDE: u32 = 36;
    let scale = SIDE as f32 / 896.;
    let mut pixels = Vec::with_capacity((SIDE * SIDE * 4) as usize);
    for y in 0..SIDE {
        for x in 0..SIDE {
            let (x, y) = ((x as f32 + 0.5) / scale, (y as f32 + 0.5) / scale);
            let mut coverage = 0f32;
            for (a, b, len) in [
                (144.15, 434.1, 258.2),
                (223.65, 672.35, 448.7),
                (493.65, 720.05, 258.2),
            ] {
                let t = ((x - a + b - y) * 0.5).clamp(0., len);
                let distance = (x - a - t).hypot(y - b + t);
                coverage = coverage.max((70.2 - distance) * scale + 0.5);
            }
            pixels.extend([0, 0, 0, (coverage * 255.) as u8]);
        }
    }
    TrayIcon::rgba(SIDE, SIDE, pixels).template(true)
}

pub fn install(handle: rune::AppHandle<State>) -> Option<Tray> {
    let spec =
        TraySpec::new("com.alexcding.cascade.rune", "Cascade Rune", icon()).tooltip("Cascade Rune");
    Tray::new(spec, move |event| {
        if let TrayEvent::Activate { token } = event {
            if let Some(token) = token {
                handle.activate(token)
            } else {
                handle.open()
            }
            handle.update(|s, tx| {
                if s.model.form.sheet == Sheet::Closed || s.model.form.start() {
                    s.act(Action::Show(Sheet::Tray), tx)
                }
            });
        }
    })
    .map_err(|e| eprintln!("Status item unavailable: {e}"))
    .ok()
}

pub fn pending(pr: &Value) -> bool {
    pr["category"] == "review" && pr["state"] == "OPEN" && pr["reviewPending"] == true
}

pub fn remaining(agent: &Value, period: &str) -> Option<u8> {
    allowance(&agent["limits"][period])
}
pub fn allowance(limit: &Value) -> Option<u8> {
    limit["usedPct"]
        .as_f64()
        .map(|v| (100. - v).clamp(0., 100.).round() as u8)
}

impl State {
    pub fn update_tray(&self) {
        let Some(tray) = &self.tray else { return };
        let m = &self.model;
        let mut tooltip = "Cascade Rune".to_string();
        let count = m.library.reviews.len();
        if count > 0 {
            tooltip.push_str(&format!(" · Pending reviews: {count}"))
        }
        let agent = m.prefs.usage_agent.cli();
        let data = &m.library.usage["agents"][agent];
        let mut title = String::new();
        for period in ["session", "weekly"] {
            if let Some(left) = remaining(data, period) {
                title = format!("{left}%");
                tooltip.push_str(&format!(" · {agent} {period}: {left}% left"));
                break;
            }
        }
        tray.set_title(title);
        tray.set_tooltip(tooltip);
    }
}
