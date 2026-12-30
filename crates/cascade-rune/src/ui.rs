//! Rune views are projections of the current model. Buttons emit semantic actions.
use super::*;
mod controls;
mod dashboard;
mod symbols;
mod web;
use rune::{Color, Cx, El, ScrollSpec, TextStyle, col, el, row, text, text_input};

use symbols::glyph;

mod inbox;
mod pages;
mod sheet;
mod sidebar_list;
mod start;
mod usage;
mod workspace;

// Match SwiftUI's distinct shapes. Capsules and circles use circular arcs.
// Continuous corners are for cards, sheets and the composer.
mod shape {
    pub const FIELD: f32 = 10.;
    /// A sidebar row.
    pub const ROW: f32 = 10.;
    pub const CARD: f32 = 14.;
    pub const COMPOSER: f32 = 22.;
    pub const TRAY: f32 = 18.;
    pub const SHEET: f32 = 20.;
    pub const POPOVER: f32 = 16.;
    pub const SEARCH: f32 = 26.;
    pub const fn capsule(height: f32) -> f32 {
        height * 0.5
    }
}

#[derive(Clone, Copy)]
struct Theme {
    dark: bool,
    settings: bool,
    /// The sidebar keeps the look it had before the quiet gray palette.
    classic: bool,
    /// Cards, fields, the composer and dialogs: white, or a little lighter than the page.
    raised: Color,
    ink: Color,
    muted: Color,
    rule: Color,
    hover: Color,
    selected: Color,
    accent: Color,
    danger: Color,
    good: Color,
    warn: Color,
    sidebar: Color,
    waiting: Color,
    done: Color,
    codex: Color,
    claude: Color,
    control: Color,
    surface: Color,
    background: u32,
}
impl Theme {
    /// Quiet grays and near black, as Mochis has them.
    fn new(dark: bool) -> Self {
        let c = |l, d| Color::srgb(if dark { d } else { l });
        let ink = c(0x1c1c1c, 0xf2f2f2);
        let background = if dark { 0x181818 } else { 0xfcfcfc };
        let raised = c(0xffffff, 0x242424);
        Self {
            classic: false,
            surface: Color::srgb(background),
            background,
            raised,
            control: raised,
            muted: c(0x626262, 0xa6a6a6),
            rule: ink.alpha(if dark { 0.11 } else { 0.08 }),
            hover: ink.alpha(0.05),
            // Mochis' wash behind a picked row.
            selected: c(0xe4e4e4, 0x303030),
            sidebar: c(0xf5f5f5, 0x121212),
            ink,
            ..Self::classic(dark)
        }
    }
    /// The palette from before, which the sidebar keeps.
    fn classic(dark: bool) -> Self {
        let c = |l, d| Color::srgb(if dark { d } else { l });
        let ink = c(0x202124, 0xf4f4f4);
        let background = if dark { 0x1e1e1e } else { 0xffffff };
        Self {
            dark,
            settings: false,
            classic: true,
            raised: Color::srgb(background),
            ink,
            background,
            surface: Color::srgb(background),
            muted: c(0x696969, 0xa2a2a2),
            rule: ink.alpha(0.105),
            hover: ink.alpha(0.055),
            selected: ink.alpha(0.10),
            accent: c(0x007aff, 0x0a84ff),
            danger: c(0xc22e30, 0xff8080),
            good: c(0x168349, 0x4ade80),
            warn: c(0xd58100, 0xffd60a),
            codex: Color::srgb(0x707af0),
            claude: Color::srgb(0xd97757),
            waiting: c(0xf5c000, 0xffd60a),
            done: c(0x1f9d68, 0x44ba82),
            sidebar: c(0xf1f2f4, 0x323232),
            control: c(0xf8f8f9, 0x303030),
        }
    }
    /// Settings uses the quiet neutral controls from macOS grouped forms.
    /// Keep the palette local so sheets and the workspace remain independent.
    fn settings(self) -> Self {
        let c = |light, dark| Color::srgb(if self.dark { dark } else { light });
        if !self.classic {
            // One quiet page with white cards, and a gray wash behind the picked section.
            let page = c(0xfcfcfc, 0x202020);
            return Self {
                settings: true,
                sidebar: page,
                surface: page,
                selected: c(0xe9e9e9, 0x303030),
                ..self
            };
        }
        let ink = c(0x141414, 0xf1f1f1);
        Self {
            settings: true,
            ink,
            muted: c(0x505457, 0xbcbec1),
            sidebar: c(0xeff0f2, 0x2c2c2c),
            selected: ink.alpha(if self.dark { 0.12 } else { 0.08 }),
            hover: ink.alpha(if self.dark { 0.095 } else { 0.055 }),
            control: c(0xf7f7f7, 0x272727),
            surface: c(0xffffff, 0x202020),
            rule: ink.alpha(if self.dark { 0.085 } else { 0.065 }),
            ..self
        }
    }
    /// How thick an outline is: a hairline, or a full point in the sidebar's look.
    fn hairline(self) -> f32 {
        if self.classic { 1. } else { 0.5 }
    }
    /// What a card is filled with: white, or a faint gray in the sidebar's look.
    fn card_fill(self) -> Color {
        if self.classic { self.ink.alpha(0.015) } else { self.raised }
    }
    /// Buttons that belong together. Mochis draws them side by side, with no capsule round them.
    fn toolbar_group(self) -> El {
        let group = row().h(36.).center_y();
        if self.classic {
            return group
                .px(1.)
                .radius(shape::capsule(36.))
                .fill(self.hover)
                .border(0.5, self.rule);
        }
        group.gap(2.)
    }
    /// A white pill with a hairline round it, flat: a button with words in a toolbar.
    fn pill(self) -> El {
        if self.classic {
            return self.toolbar_group();
        }
        row()
            .h(36.)
            .center_y()
            .radius(shape::capsule(36.))
            .fill(self.raised)
            .hover(if self.dark { Color::srgb(0x2c2c2c) } else { Color::srgb(0xf0f0f0) })
            .border(0.5, self.ink.alpha(0.07))
    }
    /// Mochis' round white button: 36 points, a hairline, no shadow.
    fn round(self, name: &str, title: &str, a: Action) -> El {
        if self.classic {
            return self.toolbar_group().child(self.icon(name, title, a));
        }
        let side = match name {
            "plus-medium" => 17.,
            "magnifying-glass" | "cross-small" => 17.,
            "chevron-right" | "back" => 15.,
            _ => 20.,
        };
        click(
            self.pill().w(36.).center().child(glyph(name, side, self.ink)),
            title,
            a,
        )
        .help(title)
        .press_scale(0.94)
    }
    /// Mochis' panel tabs: words with a faint wash behind the picked one, no track.
    fn tabs(self, key: &str, selected: usize, items: &[(&str, &str, Action)]) -> El {
        if self.classic {
            return self.segments(key, selected, items);
        }
        let mut tabs = row().key(key).label(key).role("tablist").gap(2.).center_y();
        for (i, (k, title, a)) in items.iter().enumerate() {
            let on = i == selected;
            let tab = row()
                .h(26.)
                .px(8.)
                .center_y()
                .radius(13.)
                .fill(if on { self.ink.alpha(0.07) } else { self.ink.alpha(0.) })
                .hover(self.hover)
                .child(label(*title, 13., 450., if on { self.ink } else { self.muted }));
            tabs = tabs.child(
                click(tab, title, a.clone())
                    .key(*k)
                    .role("tab")
                    .a11y_selected(on),
            );
        }
        tabs
    }
    /// A box to type in: white with a hairline in Mochis' look.
    fn field_box(self, node: El, height: f32) -> El {
        if self.classic {
            return node.radius(shape::capsule(height)).fill(self.hover);
        }
        node.radius(shape::FIELD)
            .fill(self.raised)
            .border(0.5, self.ink.alpha(0.15))
    }
    /// The line between two buttons of a group, which Mochis does not draw.
    fn group_rule(self, w: f32, h: f32) -> El {
        if self.classic {
            el().size(w, h).fill(self.rule)
        } else {
            el()
        }
    }
}
fn label(title: impl Into<String>, size: f32, weight: f32, color: Color) -> El {
    text(title.into())
        .font(TextStyle::new(size, weight))
        .color(color)
}
fn flex() -> El {
    el().grow(1.)
}
fn scroll(key: &str) -> El {
    col()
        .key(key)
        .w_full()
        .grow(1.)
        .min_h(0.)
        .scroll(ScrollSpec::default())
}
// The unfiltered list uses source indices directly. A filter shares its
// one index between Rune's key and row closures.
fn filtered_indices<T, F: FnMut(&T, &str) -> bool>(
    rows: &[T],
    query: &str,
    mut matches: F,
) -> (usize, impl Fn(usize) -> usize + Clone + use<T, F>) {
    if query.is_empty() {
        return (rows.len(), index_lookup(None));
    }
    let hits: Vec<usize> = rows
        .iter()
        .enumerate()
        .filter(|(_, row)| matches(row, query))
        .map(|(i, _)| i)
        .collect();
    (hits.len(), index_lookup(Some(std::rc::Rc::new(hits))))
}
fn index_lookup(hits: Option<std::rc::Rc<Vec<usize>>>) -> impl Fn(usize) -> usize + Clone {
    move |i| hits.as_ref().map_or(i, |hits| hits[i])
}
fn click(node: El, title: &str, a: Action) -> El {
    node.role("button")
        .label(title)
        .focusable(true)
        .hit()
        .on_press(move |s: &mut State, tx: &mut Tx| s.act(a.clone(), tx))
}
fn divider(t: Theme, side: bool, x: f32, width: f32) -> El {
    if side {
        resize_handle(t, "sidebar-divider", x - 4., width, |w, dx| {
            Action::Resize(true, w + dx)
        })
    } else {
        resize_handle(t, "pane-divider", x - 3., width, |w, dx| {
            Action::Resize(false, w - dx)
        })
    }
}
fn resize_handle(
    t: Theme,
    key: &'static str,
    left: f32,
    width: f32,
    resize: impl Fn(f32, f32) -> Action + 'static,
) -> El {
    row()
        .key(key)
        .w(7.)
        .absolute(left, 0.)
        .h_full()
        .center()
        .cursor(rune::Cursor::ResizeEw)
        .hit()
        .child(el().w(1.).h_full().fill(t.rule))
        .on_drag(move |s: &mut State, d, tx| {
            if d.phase == rune::Phase::Down {
                d.data = width
            }
            s.act(resize(d.data, d.dx), tx)
        })
}
fn error(t: Theme, message: &str) -> El {
    row()
        .key("error-banner")
        .w_full()
        .center_y()
        .px(12.)
        .py(5.)
        .fill(t.danger.alpha(0.09))
        .child(
            label(message, 13., 450., t.danger)
                .wrap()
                .grow(1.)
                .min_w(0.)
                .max_lines(5)
                .role("alert"),
        )
        .child(t.icon("cross-small", tr("Dismiss"), Action::DismissError))
}
#[cfg(target_os = "macos")]
pub(crate) fn voice_pointer(state: &(&'static str, bool), _: &mut Cx<(&'static str, bool)>) -> El {
    let t = Theme::new(true);
    col()
        .child(if state.1 {
            el().h(23.)
        } else {
            glyph("voice-pointer", 23., t.accent)
        })
        .child(
            label(state.0, 12., 560., t.ink)
                .px(9.)
                .py(4.)
                .radius(11.)
                .fill(t.control),
        )
}
fn call_bar(call: &voice::Call, m: &Model, t: Theme, available: f32) -> El {
    use voice::Sharing;
    let sharing = call.sharing();
    let status = if !call.connected() {
        tr("Connecting…")
    } else if call.muted {
        tr("Muted")
    } else if sharing == Sharing::Reading {
        tr("Reading…")
    } else {
        tr("Listening")
    };
    let caption = if m.prefs.hide_voice_captions {
        ""
    } else {
        &call.caption
    };
    let caption_toggle = if m.prefs.hide_voice_captions {
        tr("Show captions")
    } else {
        tr("Hide captions")
    };
    let share_button = (cfg!(target_os="macos") && call.connected() && !m.prefs.disable_voice_pictures).then(|| {
            let title = match sharing {
                Sharing::Off => tr("Share Screen…"),
                Sharing::Choosing => tr("Cancel"),
                Sharing::Ready | Sharing::Reading => tr("Stop Sharing"),
            };
            t.button(title, Action::Voice(voice::Command::Share))
                .key("call-share")
                .help(tr("Choose a window or display. Codex gets one image each time you ask about your screen."))
        });
    let narrow = available < 640.;
    let mut bar = col().w_full().fill(t.control);
    if narrow && !caption.is_empty() {
        bar = bar.child(
            label(caption, 12., 430., t.muted)
                .key("call-caption")
                .w_full()
                .px(12.)
                .pt(7.)
                .wrap_anywhere()
                .max_lines(2)
                .help(caption),
        );
    }
    bar.child(
        row()
            .key("voice-call")
            .w_full()
            .h(44.)
            .center_y()
            .px(10.)
            .gap(if available < 430. { 4. } else { 8. })
            .child(glyph(
                "audio-lines",
                17.,
                if call.muted || !call.connected() {
                    t.muted
                } else {
                    t.accent
                },
            ))
            .children((available >= 430.).then(|| label(status, 12., 550., t.ink)))
            .child(
                label(if narrow { "" } else { caption }, 12., 430., t.muted)
                    .help(caption)
                    .truncate()
                    .grow(1.)
                    .min_w(0.),
            )
            .child(
                t.icon(
                    "captions",
                    caption_toggle,
                    Action::Voice(voice::Command::Captions),
                )
                .key("voice-call-captions")
                .disabled(m.prefs.quiet_voice)
                .size(28., 28.)
                .fill(if m.prefs.hide_voice_captions {
                    t.control
                } else {
                    t.selected
                }),
            )
            .children(share_button)
            .child(
                t.button(
                    if call.muted { tr("Unmute") } else { tr("Mute") },
                    Action::Voice(voice::Command::Mute),
                )
                .key("call-mute")
                .disabled(!call.connected()),
            )
            .child(
                // The status is a symbol alone where the bar is narrow, and so is this.
                if narrow {
                    t.icon("phone", tr("Hang Up"), Action::Voice(voice::Command::Cancel))
                } else {
                    t.button(tr("Hang Up"), Action::Voice(voice::Command::Cancel))
                }
                .key("call-end"),
            ),
    )
}

pub fn view(s: &State, cx: &mut Cx<State>) -> El {
    let m = &s.model;
    let dark = match m.scheme {
        rune::ColorScheme::Dark => true,
        rune::ColorScheme::Light => false,
        _ => cx.system_dark(),
    };
    let t = Theme::new(dark);
    cx.foreground(t.ink);
    let width = cx.window_width();
    let start = m.form.start() || m.form.parent.is_some();
    let split = !start
        && !m.form.project_page()
        && (s.viewer.is_some()
            || (m.page.workspace()
                && !m.inspector_hidden()
                && (!m.folder().is_empty() || m.web().is_some())));
    let maximized = split && (m.work.maximized || width < Model::MIN_THREE && !m.hide_sidebar);
    let min_body = if split && !maximized {
        Model::MIN_SPLIT
    } else {
        360.
    };
    let sidebar = if m.hide_sidebar {
        0.
    } else {
        m.sidebar.min(width - min_body)
    };
    let available = width - sidebar;
    let pane = if !split {
        0.
    } else if maximized {
        available
    } else {
        m.pane.min(available - 360.)
    };
    let main_width = available - pane;
    let mut window = row()
        .key("window")
        .on_layout_tx(|s: &mut State, [_, _, w, _], tx| {
            if s.model.narrow != (w < Model::MIN_THREE) {
                s.act(Action::WindowWidth(w), tx)
            }
        })
        .w_full()
        .h_full()
        .on_paste(|s: &mut State, value, tx| {
            if s.model.form.sheet != Sheet::Closed || s.viewer.is_some() {
                return;
            }
            let pane = match tx.focused() {
                Some(key)
                    if s.model.work.terminal
                        && !s.model.work.maximized
                        && s.current_terminal()
                            .is_some_and(|sh| key == format!("terminal-{}", sh.mount)) =>
                {
                    None
                }
                Some(key) if !s.model.inspector_hidden() => {
                    let Some(id) = key.strip_prefix("pane-shell-").and_then(|n| n.parse().ok())
                    else {
                        return;
                    };
                    Some(id)
                }
                _ => return,
            };
            if let Some(shell) = s.terminal_for(pane) {
                shell.paste(value)
            }
        });
    if !m.hide_sidebar {
        window = window.child(sidebar_view(s, t, sidebar))
    }
    let mut content = col().grow(1.).min_w(0.).h_full().fill(t.surface);
    let mut body = row().w_full().grow(1.).min_h(0.);
    if m.form.project_page() {
        body = body.child(sheet::project::view(m, t, cx.window_height()));
    } else if start {
        let f = m.form.parent.as_deref().unwrap_or(&m.form);
        body = body.child(start::view(s, f, t, available));
    } else if !maximized {
        let mut main = col()
            .grow(1.)
            .min_w(0.)
            .h_full()
            .clip_rounded(0.)
            .child(toolbar(s, t, split));
        main = main.child(if m.page.pulls() {
            inbox::view(s, t, main_width)
        } else if m.page.workspace() || m.page.peer().is_some() {
            workspace::view(s, cx, t, main_width)
        } else {
            pages::view(
                m,
                t,
                main_width,
                matches!(m.page, Page::Board(_)) && cx.is_app_dragging(),
            )
        });
        body = body.child(main)
    }
    if split {
        body = body.child(if let Some(v) = &s.viewer {
            col()
                .key("viewer-pane")
                .w(pane)
                .h_full()
                .clip_rounded(0.)
                .child(viewer::view(v, t, pane))
        } else {
            workspace::inspector(s, cx, t, pane, maximized)
        });
    }
    content = content.child(body);
    let notice = s
        .voice_tasks
        .reports
        .front()
        .map(|r| (r, tr("Dismiss"), voice::Command::DismissReport))
        .or_else(|| {
            s.voice_tasks.open.iter().find(|task| task.fired).map(|r| {
                (
                    &r.title,
                    if r.following() { tr("Stop") } else { tr("Dismiss") },
                    voice::Command::StopTasks(Some(r.number)),
                )
            })
        });
    if let Some((title, button, dismiss)) = notice {
        content = content.child(
            row()
                .key("voice-reminder")
                .w_full()
                .h(40.)
                .center_y()
                .px(12.)
                .gap(8.)
                .fill(t.control)
                .child(glyph("audio-lines", 16., t.accent))
                .child(
                    label(title, 13., 500., t.ink)
                        .min_w(0.)
                        .grow(1.)
                        .truncate()
                        .help(title),
                )
                .child(
                    t.button(button, Action::Voice(dismiss))
                        .key("dismiss-voice-reminder"),
                ),
        );
    }
    if s.voice.listening() {
        let status = if s.voice.pending.is_some() {
            "Waiting for Codex…"
        } else {
            tr("Listening for commands")
        };
        content = content.child(
            row()
                .key("voice-listening")
                .w_full()
                .h(44.)
                .px(12.)
                .gap(8.)
                .center_y()
                .fill(t.control)
                .child(glyph("microphone", 16., t.accent))
                .child(label(status, 12., 550., t.ink))
                .child(
                    label(&s.voice.note, 12., 430., t.muted)
                        .grow(1.)
                        .min_w(0.)
                        .truncate()
                        .help(&s.voice.note),
                )
                .child(
                    t.button(tr("Stop"), Action::Voice(voice::Command::Cancel))
                        .key("stop-listening"),
                ),
        );
    }
    if let Some(call) = &s.call {
        content = content.child(call_bar(call, m, t, available));
    }
    if !m.error.is_empty() && m.form.sheet == Sheet::Closed {
        content = content.child(error(t, tr(&m.error)))
    }
    window = window.child(content);
    // Hit areas overlap both panes. The hairline consumes no layout width.
    if !m.hide_sidebar {
        window = window.child(divider(t, true, sidebar, sidebar))
    }
    if split && !maximized {
        window = window.child(divider(t, false, width - pane, pane))
    }
    if m.form.chooser.open {
        window = window.child(sheet::start_models(m, t, width, sidebar))
    } else if m.form.branch_picker {
        window = window.child(sheet::branches(m, t, width, cx.window_height(), sidebar))
    } else if m.form.sheet != Sheet::Closed
        && !m.form.start()
        && (!m.form.project_page() || m.form.picking_icon)
    {
        window = window.child(sheet::view(
            s,
            t,
            width,
            cx.window_height(),
            main_width,
            pane,
        ))
    }
    window.child(
        el().key(format!("palette-{dark}-{}", m.code_size))
            .size(0., 0.)
            .absolute(0., 0.)
            .on_mount(move |s: &mut State, tx| {
                s.dark = dark;
                s.sync_icons();
                s.review.look(dark, "Menlo");
                s.diff
                    .look(dark, t.background, "Menlo", s.model.code_size as f32);
                tx.instant()
            }),
    )
}
mod viewer;
fn toolbar(s: &State, t: Theme, split: bool) -> El {
    let m = &s.model;
    let mut bar = row()
        .w_full()
        .h(52.)
        .center_y()
        .pl(if m.hide_sidebar { 86. } else { 20. })
        .pr(8.)
        .gap(9.)
        .window_drag();
    if m.hide_sidebar {
        bar = bar.child(
            t.round("sidebar-simple-left-wide", tr("Show Sidebar"), Action::Sidebar)
                .key("show-sidebar-group"),
        )
    }
    if matches!(m.page, Page::Review(_)) {
        bar = bar.child(
            t.round("back", tr("Pull Requests"), Action::Select(Page::Pulls))
                .key("back-to-pulls"),
        )
    }
    bar = bar.child(workspace::quick::title(m, t));
    if matches!(m.page, Page::Dashboard | Page::Tickets | Page::Board(_)) {
        return bar.child(
            click(
                t.pill()
                    .key("new-project-group")
                    .px(12.)
                    .gap(7.)
                    .child(glyph("plus-medium", 18., t.ink))
                    .child(label(tr("New Project"), 13., 440., t.ink)),
                tr("New Project"),
                Action::Show(Sheet::Project),
            )
            .key("new-project"),
        );
    }
    if m.page == Page::Automation
        && m.automation.draft.is_none()
        && m.automation.history.is_none()
        && m.automation.deleting.is_none()
    {
        bar = bar.child(pages::automation::start(m, t));
    }
    if m.page.workspace() || matches!(m.page, Page::RemoteTask(..)) {
        let remote = matches!(m.page, Page::RemoteTask(..));
        bar = bar
            .child(
                t.round(
                    if remote { "globe" } else { "iphone" },
                    if remote {
                        tr("Paired Mac Tabs")
                    } else {
                        tr("Simulator")
                    },
                    Action::Screen(crate::viewer::Control::Toggle),
                )
                .key("viewer-toggle"),
            )
            .child(t.workspace_mode(m.work.terminal));
        if !split && (!m.folder().is_empty() || m.web().is_some()) {
            bar = bar.child(
                t.round(
                    "sidebar-simple-right-wide",
                    tr("Show Inspector"),
                    Action::Inspector,
                )
                .key("show-pane"),
            )
        }
    } else {
        bar = bar.child(
            t.round(
                "arrow-rotate-counter-clockwise",
                tr("Refresh"),
                Action::Refresh,
            )
            .key("refresh-group"),
        );
    }
    bar
}
fn sidebar_view(s: &State, t: Theme, width: f32) -> El {
    let m = &s.model;
    let data = &m.library;
    let top = row()
        .w_full()
        .h(52.)
        .window_drag()
        .pl(if width < 240. { 88. } else { 96. })
        .pr(12.5)
        .center_y()
        // As Mochis' sidebar: the toggle bare, then Search and New as round white buttons.
        .gap(10.)
        .child(flex())
        .child(
            rune_kit::IconButton::from_el(glyph("sidebar-simple-left-wide", 18., t.muted))
                .variant(rune_kit::IconButtonVariant::Ghost)
                .label(tr("Hide Sidebar"))
                .help(tr("Hide Sidebar"))
                .size_px(36., 36.)
                .on_press(|s: &mut State, tx: &mut Tx| s.act(Action::Sidebar, tx))
                .build(t.kit())
                .radius(18.)
                .key("toggle-sidebar"),
        )
        .child(t.round("magnifying-glass", tr("Search"), Action::Show(Sheet::Search)).key("search"))
        .child(t.round("plus-medium", tr("New Task"), Action::Show(Sheet::Task)).key("new-task"));
    let mut items = col().w_full().pt(1.).px(10.).gap(2.);
    for (page, name, title) in [
        (Page::Dashboard, "board", tr("Dashboard")),
        (Page::Pulls, "pull-request", tr("Pull Requests")),
        (Page::Automation, "history", tr("Automation")),
    ] {
        let pulls = page == Page::Pulls;
        let mut line = nav(t, m, page, title, name);
        if pulls {
            let n: usize = data.projects.iter().map(|p| p.prs.len()).sum();
            if n > 0 {
                line = line.child(label(n.to_string(), 11.5, 450., t.muted))
            }
        }
        items = items.child(line)
    }
    items = sidebar_list::append(items, t, m);
    let name = &data.account;
    let footer = click(
        row()
            .h(42.)
            .min_w(0.)
            .grow(1.)
            .pl(17.)
            .gap(9.)
            .center_y()
            .hover(t.hover)
            .child(if data.account.is_empty() {
                glyph("settings-gear-1", 18., t.muted)
            } else {
                row()
                    .size(20., 20.)
                    .radius(10.)
                    .center()
                    .fill(t.accent.alpha(0.16))
                    .child(label(
                        name.chars().take(1).collect::<String>().to_uppercase(),
                        12.,
                        550.,
                        t.accent,
                    ))
            })
            .children(
                (!name.is_empty()).then(|| label(name.as_str(), 13., 460., t.muted).truncate()),
            ),
        tr("Account and usage"),
        Action::Show(Sheet::Account),
    );
    col()
        .key("sidebar")
        .w(width)
        .h_full()
        .fill(t.sidebar)
        .child(top)
        .child(scroll("sidebar-list").child(items))
        .child(
            row()
                .w_full()
                .center_y()
                .pr(10.)
                .child(footer.key("account"))
                .children(
                    (!m.prefs.hide_voice_button
                        || s.voice.listening()
                        || s.voice.until.is_some()
                        || s.call.is_some())
                    .then(|| {
                        t.icon(
                            "audio-lines",
                            tr("Voice Control"),
                            Action::Voice(voice::Command::Toggle),
                        )
                        .key("sidebar-voice")
                    }),
                ),
        )
}
fn nav(t: Theme, m: &Model, page: Page, title: &str, icon: &str) -> El {
    let selected = (page == m.page
        || page == Page::Dashboard && m.page.tickets()
        || page == Page::Pulls && m.page.pulls())
        && !m.form.start()
        && !m.form.project_page()
        && m.form.parent.is_none();
    let mut line = row()
        .key(format!("nav-{page:?}"))
        .h(32.)
        .w_full()
        .center_y()
        .radius(shape::ROW)
        .continuous_corners()
        .px(12.)
        .gap(9.)
        .fill(if selected {
            t.selected
        } else {
            t.ink.alpha(0.)
        })
        .hover(t.hover);
    line = line.child(glyph(icon, 16., t.ink));
    line = line.child(
        label(title, 13.5, 410., t.ink)
            .truncate()
            .min_w(0.)
            .grow(1.),
    );
    click(line, title, Action::Select(page)).a11y_selected(selected)
}
#[cfg(test)]
pub(crate) use dashboard::warnings as dashboard_warnings;
