//! Rune Kit owns interaction, keyboard navigation and accessibility.
//! The Mac theme supplies dimensions, colors and vector glyphs.
use super::*;
use rune_kit::{
    BySize, Button, ButtonMetrics, DialogMetrics, FieldMetrics, IconButton, IconButtonVariant, Kit,
    MenuMetrics, Radius, SegmentedControl, SegmentedLook, SegmentedMetrics,
};
use std::sync::OnceLock;

impl Theme {
    pub(super) fn kit(self) -> &'static Kit {
        static THEMES: [OnceLock<Kit>; 8] = [const { OnceLock::new() }; 8];
        let slot = self.dark as usize + 2 * self.settings as usize + 4 * self.classic as usize;
        THEMES[slot].get_or_init(|| {
            let mut kit = Kit::neutral(self.dark);
            kit.ty.ui = TextStyle::new(12.5, 550.);
            if !self.classic {
                self.quiet(&mut kit);
                return kit;
            }
            kit.metrics.segmented = Some(SegmentedMetrics {
                height: 34.,
                padding_x: 10.,
                radius: shape::capsule(36.),
                inset: 2.,
                gap: 0.,
            });
            kit.metrics.segmented_look = Some(SegmentedLook {
                track_fill: self.hover,
                track_border_width: 0.5,
                track_border_color: self.rule,
                indicator_fill: if self.dark {
                    self.control
                } else {
                    self.surface
                },
                indicator_border_color: self.rule,
                indicator_border_width: 0.5,
                active_ink: self.ink,
                inactive_ink: self.muted,
                flat: true,
            });
            if self.settings {
                kit.metrics.segmented = Some(SegmentedMetrics {
                    height: 24.,
                    padding_x: 6.,
                    radius: 6.,
                    inset: 1.,
                    gap: 0.,
                });
                kit.metrics.segmented_look = Some(SegmentedLook {
                    track_fill: self.ink.alpha(0.08),
                    track_border_width: 0.,
                    track_border_color: self.rule,
                    indicator_fill: self.ink.alpha(0.13),
                    indicator_border_width: 0.,
                    indicator_border_color: self.rule,
                    active_ink: self.ink,
                    inactive_ink: self.muted,
                    flat: true,
                });
            }
            kit
        })
    }
    /// Mochis' kit: round corners, pill buttons, a white menu and a gray track
    /// with a white thumb for a segmented control.
    fn quiet(self, kit: &mut Kit) {
        let over = |amount| (if self.dark { Color::WHITE } else { Color::BLACK }).alpha(amount);
        let hex = |light: u32, dark: u32| Color::srgb(if self.dark { dark } else { light });
        let c = &mut kit.c;
        (c.page, c.bg_base, c.bg_deep) = (self.surface, self.surface, self.surface);
        (c.layer_01, c.layer_02) = (hex(0xf5f5f5, 0x202020), hex(0xf0f0f0, 0x282828));
        (c.layer_03, c.layer_04) = (hex(0xe4e4e4, 0x303030), hex(0xd6d6d6, 0x3c3c3c));
        (c.bg_button_neutral, c.surface_raised) = (self.raised, self.raised);
        (c.bg_contrast, c.bg_icon_button_contrast) = (self.ink, self.ink);
        (c.text_base, c.text_muted) = (self.ink, self.muted);
        (c.icon_base, c.icon_muted) = (self.ink, self.muted);
        (c.border_muted, c.border_base, c.border_strong) = (over(0.07), over(0.15), over(0.18));
        (c.hover, c.pressed) = (over(0.05), over(0.08));
        kit.ty.ui = TextStyle::new(13., 460.);
        kit.radius = Radius { xs: 4., sm: 7., md: 9., lg: 12., xl: 16. };
        let button = |height: f32, padding_x, icon| ButtonMetrics {
            height,
            padding_x,
            radius: height / 2.,
            icon,
        };
        kit.metrics.button = Some(BySize {
            mini: button(18., 8., 12.),
            small: button(22., 10., 14.),
            regular: button(28., 13., 16.),
            large: button(32., 16., 16.),
            extra_large: button(38., 20., 16.),
        });
        kit.metrics.dialog = Some(DialogMetrics {
            radius: shape::SHEET,
            padding: 16.,
            fill: Some(self.raised),
            ..DialogMetrics::kit(kit)
        });
        kit.metrics.menu = Some(MenuMetrics {
            padding: 5.,
            fill: Some(self.raised),
            ..MenuMetrics::kit(kit)
        });
        kit.metrics.field = Some(FieldMetrics {
            height: 32.,
            padding_x: 11.,
            radius: shape::FIELD,
            ..FieldMetrics::kit(kit)
        });
        // Mochis' tabs: no track, the words alone, and a faint wash behind the picked one.
        kit.metrics.segmented = Some(SegmentedMetrics {
            height: 30.,
            padding_x: 10.,
            radius: 15.,
            inset: 0.,
            gap: 2.,
        });
        kit.metrics.segmented_look = Some(SegmentedLook {
            track_fill: Color::TRANSPARENT,
            track_border_width: 0.,
            track_border_color: Color::TRANSPARENT,
            indicator_fill: self.ink.alpha(if self.dark { 0.1 } else { 0.07 }),
            indicator_border_color: Color::TRANSPARENT,
            indicator_border_width: 0.,
            active_ink: self.ink,
            inactive_ink: self.muted,
            flat: true,
        });
    }
    pub(super) fn microphone(self, s: &State, target: voice::Composer) -> El {
        self.icon(
            "microphone",
            tr("Dictate using Codex (up to 60 seconds)"),
            Action::Voice(voice::Command::Inline(target)),
        )
        .key(format!("{}-mic", target.key()))
        .size(28., 32.)
        .disabled(
            s.model.requests.busy
                || s.call.is_some()
                || s.voice.listening()
                || s.voice.composer().is_some()
                || !cfg!(target_os = "macos"),
        )
    }
    pub(super) fn composer(
        self,
        s: &State,
        target: voice::Composer,
        input: El,
        controls: El,
    ) -> El {
        let active = s.voice.composer() == Some(target);
        let controls = if active {
            let recording = s.voice.until.is_some();
            row()
                .w_full()
                .h(32.)
                .center_y()
                .gap(6.)
                .key("dictation-strip")
                .child(glyph(
                    "audio-lines",
                    18.,
                    if recording { self.danger } else { self.muted },
                ))
                .child(
                    label(
                        if recording {
                            tr("Recording…")
                        } else {
                            tr("Transcribing…")
                        },
                        13.,
                        460.,
                        self.ink,
                    )
                    .grow(1.)
                    .min_w(0.)
                    .truncate(),
                )
                .child(
                    self.button(tr("Cancel"), Action::Voice(voice::Command::Cancel))
                        .key("dictation-cancel"),
                )
                .children(recording.then(|| {
                    self.primary(tr("Finish"), Action::Voice(voice::Command::Finish))
                        .key("dictation-finish")
                }))
        } else {
            controls
        };

        col()
            .w_full()
            .radius(shape::COMPOSER)
            .continuous_corners()
            .pt(18.)
            .px(10.)
            .pb(10.)
            .gap(14.)
            .fill(self.control)
            .border(if self.classic { 1. } else { 0.5 }, if self.classic { self.rule } else { self.ink.alpha(0.15) })
            .max_w(810.)
            .key("composer")
            .child(input.disabled(active))
            .child(controls)
    }
    // Geometry from Rune's examples/settings. Keep a stable knob across toggles.
    pub(super) fn switch(self, on: bool, action: Action, disabled: bool) -> El {
        self.switch_with(on, disabled, move |s, tx| s.act(action.clone(), tx))
    }
    pub(super) fn switch_with(
        self,
        on: bool,
        disabled: bool,
        toggle: impl Fn(&mut State, &mut Tx) + 'static,
    ) -> El {
        let (w, h, knob, kh) = if self.settings {
            (36., 17., 19., 13.)
        } else {
            (38., 22., 18., 18.)
        };
        el().role("switch")
            .checked(on)
            .size(w, h)
            .radius(h / 2.)
            .fill(if on {
                self.accent
            } else {
                self.ink.alpha(0.20)
            })
            .disabled(disabled)
            .opacity(if disabled { 0.45 } else { 1. })
            .focusable(true)
            .hit()
            .on_press(toggle)
            .child(
                el().key("knob")
                    .size(knob, kh)
                    .absolute(if on { w - knob - 2. } else { 2. }, 2.)
                    .radius(kh / 2.)
                    .fill(Color::WHITE)
                    .motion(rune::tok::motion::SNAPPY),
            )
    }
    pub(super) fn checkbox(self, title: &str, checked: bool, action: Action, disabled: bool) -> El {
        rune_kit::Checkbox::new(checked)
            .label(title)
            .on_toggle_tx(move |s: &mut State, tx| s.act(action.clone(), tx))
            .build(self.kit())
            .disabled(disabled)
            .opacity(if disabled { 0.45 } else { 1. })
    }
    pub(super) fn popup(
        self,
        key: &'static str,
        title: &str,
        node: El,
        open: impl Fn(&Model, &mut Tx) + 'static,
    ) -> El {
        node.key(key)
            .role("button")
            .label(title)
            .focusable(true)
            .hit()
            .hover(self.hover)
            .press_scale(0.97)
            .on_press(move |s: &mut State, tx: &mut Tx| open(&s.model, tx))
    }
    pub(super) fn icon(self, name: &str, title: &str, a: Action) -> El {
        let side = match name {
            "plus-medium" => 16.,
            "chevron-right" | "back" | "cross-small" => 15.,
            _ => 21.,
        };
        IconButton::from_el(glyph(name, side, self.ink))
            .variant(IconButtonVariant::Ghost)
            .label(title)
            .help(title)
            .size_px(36., 32.)
            .on_press(move |s: &mut State, tx: &mut Tx| s.act(a.clone(), tx))
            .build(self.kit())
            .radius(shape::capsule(32.))
            .press_scale(0.94)
    }
    pub(super) fn button(self, title: &str, a: Action) -> El {
        self.push_button(title, a, false, false)
    }
    pub(super) fn primary(self, title: &str, a: Action) -> El {
        self.push_button(title, a, true, false)
    }
    pub(super) fn push_button(self, title: &str, a: Action, primary: bool, disabled: bool) -> El {
        let primary = primary && !disabled;
        // Mochis' main button is near black with the page's color for its words.
        // A button that deletes stays red.
        let danger = self.accent == self.danger;
        let fill = match (primary, self.classic) {
            (true, false) if !danger => self.ink,
            (true, _) => self.accent,
            (false, _) => self.ink.alpha(if self.dark { 0.13 } else { 0.075 }),
        };
        let ink = match (primary, self.classic) {
            (true, false) if !danger => self.surface,
            (true, _) => Color::WHITE,
            (false, _) => self.ink,
        };
        let text = title.to_string();
        Button::new(title)
            .disabled(disabled)
            .skin_with(move |s| {
                s.fill(fill)
                    .sheen(None)
                    .shadows(vec![])
                    .ring(None)
                    .ink(ink)
                    .hover(self.ink.alpha(0.06))
                    .pressed(Color::BLACK.alpha(0.14))
            })
            .label_with(move |_, _| label(text, 13., if primary { 530. } else { 460. }, ink))
            .on_press(move |s: &mut State, tx: &mut Tx| s.act(a.clone(), tx))
            .build(self.kit())
            .h(if self.settings && self.classic { 24. } else { 28. })
            .radius(if self.settings && self.classic {
                6.
            } else {
                shape::capsule(28.)
            })
            .px(14.)
            .press_scale(0.97)
    }
    pub(super) fn segments(self, key: &str, selected: usize, items: &[(&str, &str, Action)]) -> El {
        let names: Vec<_> = items.iter().map(|i| i.1).collect();
        let actions: Vec<_> = items.iter().map(|i| i.2.clone()).collect();
        let mut group = SegmentedControl::new(&names, Some(selected))
            .key(key)
            .label(key)
            .fit();
        for (i, (key, _, _)) in items.iter().enumerate() {
            group = group.segment_key(i, *key)
        }
        group
            .on_pick(move |s: &mut State, i, tx| s.act(actions[i].clone(), tx))
            .build(self.kit())
            .h(if self.classic { 36. } else { 30. })
    }
    pub(super) fn workspace_mode(self, terminal: bool) -> El {
        let control = SegmentedControl::new(&[tr("Terminal"), tr("Chat")], Some(usize::from(!terminal)))
            .key("workspace-mode")
            .label(tr("Session view"))
            .icon_only(true)
            .icon_size(24.)
            .segment_size(40., 32.)
            .segment_key(0, "Terminal")
            .segment_key(1, "Chat")
            .help(0, tr("Terminal"))
            .help(1, tr("Chat"))
            .icon_with(0, |ink| glyph("tool-terminal", 21., ink))
            .icon_with(1, |ink| glyph("chat-bubbles", 24., ink))
            .on_pick(|s: &mut State, i, tx| s.act(Action::Terminal(i == 0), tx));
        if self.classic {
            return control.build(self.kit()).radius(shape::capsule(32.));
        }
        // Mochis' segmented control: a gray track with a white thumb.
        control.build(self.kit())
    }
}
