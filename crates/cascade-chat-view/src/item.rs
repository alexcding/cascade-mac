//! What a chat is made of, each thing in a row of its own: here is how each looks. `output.rs` makes them from a thread, as
//! Alma lays out an agent's work; the window for the view by itself (`mac/page.rs`) reads them as JSON.
//! Sizes are for text of 16 points, scaled as everything is (`Metrics::unit`).
use serde::Deserialize;

#[derive(Clone, Debug, PartialEq, Deserialize)]
pub struct Item {
    pub id: String,
    /// The room under it.
    #[serde(default)]
    pub gap: f32,
    #[serde(flatten)]
    pub kind: Kind,
}

#[derive(Clone, Debug, PartialEq, Deserialize)]
#[serde(tag = "kind", rename_all = "lowercase")]
pub enum Kind {
    /// What the person sent; `extras` is how much more went with it that has no picture here.
    /// `queued`: it waits in the chat's queue, and may be sent now (Steer) or taken back into the box. `lost`: left there with
    /// nothing to wait for (the app quit, or the agent was stopped, while it waited): it goes only when sent (Send).
    User { text: String, #[serde(default)] files: Vec<String>, #[serde(default)] extras: usize, copy: Option<String>, time: Option<String>, #[serde(default)] queued: bool, #[serde(default)] lost: bool },
    /// The agent's words; `live` while it writes them, `muted` when it said them on the way.
    Text { text: String, #[serde(default)] live: bool, #[serde(default)] muted: bool, #[serde(default)] inset: u8 },
    /// A tool call, or a run of them.
    Line {
        parts: Vec<Part>, icon: Option<String>, #[serde(default)] inset: u8, toggle: Option<String>, #[serde(default)] open: bool, #[serde(default)] chevron: bool,
        #[serde(default)] shimmer: bool, #[serde(default)] added: u32, #[serde(default)] removed: u32, #[serde(skip)] state: State,
    },
    /// What the agent thought, under its line.
    Thought { text: String, #[serde(default)] inset: u8 },
    /// The conversation's last line while the agent works; with `since` it counts from then and has the sheen.
    Working { text: String, since: Option<f64> },
    Divider { text: String },
    Banner { title: String, text: String },
    /// What a tool call was given or gave back.
    Detail { title: Option<String>, text: String, note: Option<String>, #[serde(default)] failed: bool, #[serde(default)] inset: u8 },
    Plan { text: String },
    Note { text: String },
    /// Under a finished reply.
    Foot { copy: Option<String>, time: Option<String>, worked: Option<String>, #[serde(skip)] changed: Option<Changed> },
}
#[derive(Clone, Debug, PartialEq, Deserialize)]
pub struct Part { pub text: String, #[serde(default)] pub failed: bool, #[serde(default)] pub strong: bool, #[serde(default)] pub faint: bool }
impl Part { pub fn of(text: impl Into<String>) -> Self { Self { text: text.into(), failed: false, strong: false, faint: false } } }
/// How a tool call stands, at its line's end.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum State { #[default] None, Runs, Done, Failed }
/// What a turn changed; with `review` a press shows it, told as that key.
#[derive(Clone, Debug, PartialEq)]
pub struct Changed { pub files: u32, pub added: u32, pub removed: u32, pub review: Option<String> }

/// What the reader did that is the app's to answer.
#[derive(Clone, Debug, PartialEq)]
pub enum Act { Toggle(String), Link(String), Copied }
impl Item {
    /// The items of a JSON list. One this does not know shows nothing and keeps its place, as what comes later is told by it.
    pub fn list(json: &str) -> Vec<Item> {
        let all: Vec<serde_json::Value> = serde_json::from_str(json).unwrap_or_default();
        all.into_iter().map(|v| {
            let id = v["id"].as_str().unwrap_or_default().to_string();
            serde_json::from_value(v).unwrap_or(Item { id, gap: 0., kind: Kind::Note { text: String::new() } })
        }).collect()
    }
    /// Its Markdown, for the kinds that are.
    pub fn markdown(&self) -> Option<&str> {
        match &self.kind { Kind::User { text, .. } | Kind::Text { text, .. } | Kind::Plan { text } => Some(text), _ => None }
    }
    pub fn is_user(&self) -> bool { matches!(self.kind, Kind::User { .. }) }
    /// What the person wrote, of one of their messages.
    pub(crate) fn user_text(&self) -> Option<&str> { if let Kind::User { text, .. } = &self.kind { Some(text) } else { None } }
    pub(crate) fn live(&self) -> bool { matches!(self.kind, Kind::Text { live: true, .. }) }
    /// It moves by itself: a sheen passes over it, and it may count the time.
    pub(crate) fn moves(&self) -> bool {
        matches!(self.kind, Kind::Line { shimmer: true, .. } | Kind::Line { state: State::Runs, .. } | Kind::Working { since: Some(_), .. })
    }
}

/// Synara's `formatClockDuration`.
pub fn clock(ms: f64) -> String {
    let s = (ms.max(0.) / 1000.) as u64;
    let two = |a: u64, x: &str, b: u64, y: &str| if b > 0 { format!("{a}{x} {b}{y}") } else { format!("{a}{x}") };
    match s {
        0..60 => format!("{s}s"),
        60..3_600 => two(s / 60, "m", s % 60, "s"),
        3_600..86_400 => two(s / 3_600, "h", s % 3_600 / 60, "m"),
        _ => two(s / 86_400, "d", s % 86_400 / 3_600, "h"),
    }
}

/// Synara's `shimmer`: a band goes over the words from the left every two seconds, in 40 steps, where they are a fifth as dark.
pub(crate) mod sheen {
    pub const STEPS: u32 = 40;
    pub const STEP: std::time::Duration = std::time::Duration::from_millis(50);
    /// How much of the ink is gone in the band's middle.
    pub const FADE: f32 = 0.8;
    /// Where the band's middle is at `step`, and how far it goes to each side of it (8 letters), as parts of the width of `letters`.
    pub fn band(letters: usize, step: u32) -> (f32, f32) {
        let (n, spread) = (letters.max(1) as f32, 8.);
        ((-spread + (n + 2. * spread) * step as f32 / STEPS as f32) / n, spread / n)
    }
    /// The band as a gradient from end to end of the words: how much of the ink is gone at each place, those outside them left out.
    pub fn stops(letters: usize, step: u32) -> [(f32, f32); 5] {
        let (middle, spread) = band(letters, step);
        [0., middle - spread, middle, middle + spread, 1.].map(|at| {
            let at = at.clamp(0., 1.);
            (at, FADE * (1. - (at - middle).abs() / spread).max(0.))
        })
    }
}

#[cfg(test)]
mod tests {
    use super::{Item, Kind, clock, sheen};
    #[test]
    fn reads_what_the_script_writes() {
        let items = Item::list(r#"[{"id":"a","kind":"user","gap":16,"text":"hi","copy":"hi","time":"9:41"},{"id":"b","kind":"line","gap":14,"inset":0,"icon":"tool-terminal","parts":[{"text":"Ran ls"},{"text":" · failed","failed":true}],"toggle":"b","open":false},
            {"id":"c","kind":"working","gap":8,"text":"Working for ","since":1791222517343},{"id":"d","kind":"from-later"},{"id":"e","kind":"divider","text":"","gap":12},{"id":"f","kind":"text","gap":14,"text":"Done.","live":true}]"#);
        assert_eq!(items.iter().map(|i| i.id.as_str()).collect::<Vec<_>>(), ["a", "b", "c", "d", "e", "f"]);
        assert!(items[0].is_user() && items[5].live());
        assert!(matches!(&items[3].kind, Kind::Note { text } if text.is_empty()) && items[3].gap == 0.);
        assert!(items[2].moves() && !items[1].moves());
        assert!(matches!(&items[1].kind, Kind::Line { parts, toggle: Some(_), .. } if parts[1].failed));
    }
    #[test]
    fn tells_time_as_synara_does() {
        for (ms, text) in [(900., "0s"), (59_999., "59s"), (60_000., "1m"), (83_000., "1m 23s"), (3_600_000., "1h"), (3_720_000., "1h 2m"), (90_000_000., "1d 1h")] { assert_eq!(clock(ms), text) }
    }
    #[test]
    fn the_sheen_passes_from_end_to_end() {
        let (first, spread) = sheen::band(10, 0);
        let (last, _) = sheen::band(10, sheen::STEPS);
        assert!((first + spread).abs() < 1e-4 && (last - spread - 1.).abs() < 1e-4, "off both ends: {first} {last}");
        assert!((sheen::band(10, sheen::STEPS / 2).0 - 0.5).abs() < 1e-4);
    }
    #[test]
    fn the_sheen_stays_on_the_words() {
        for (letters, step) in [(1, 0), (20, 0), (20, 5), (20, 20), (20, 35), (20, sheen::STEPS), (90, 13)] {
            let stops = sheen::stops(letters, step);
            assert!(stops.is_sorted_by(|a, b| a.0 <= b.0) && stops[0].0 == 0. && stops[4].0 == 1., "{stops:?}");
            assert!(stops.iter().all(|s| (0. ..=sheen::FADE).contains(&s.1)), "{stops:?}");
        }
        // Clear before it comes and after it has gone, darkest in the middle, and part of it as it enters.
        assert!(sheen::stops(20, 0).iter().chain(&sheen::stops(20, sheen::STEPS)).all(|s| s.1 < 1e-4));
        assert_eq!(sheen::stops(20, 20)[2], (0.5, sheen::FADE));
        let entering = sheen::stops(20, 5)[0].1;
        assert!(entering > 0. && entering < sheen::FADE, "{entering}");
    }
}
