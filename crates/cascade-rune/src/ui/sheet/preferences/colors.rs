use super::*;
use crate::themes::Surface;
use rune_kit::SegmentedControl;

pub(super) fn themes(m: &Model, t: Theme, body: El, surface: Surface) -> El {
    let mut group = card(t);
    for (dark, title) in [(true, "Dark"), (false, "Light")] {
        let key = match (surface, dark) {
            (Surface::Terminal, true) => "settings-terminal-theme-dark",
            (Surface::Terminal, false) => "settings-terminal-theme-light",
            (Surface::Editor, true) => "settings-editor-theme-dark",
            (Surface::Editor, false) => "settings-editor-theme-light",
        };
        let selected = surface.selected(&m.prefs, dark);
        if !dark {
            group = group.child(rule(t))
        }
        let choice = picker(
            t,
            key,
            if selected.is_empty() {
                tr("Default")
            } else {
                selected
            },
            move |m, tx| {
                let current = surface.selected(&m.prefs, dark);
                let menu = PopupMenu::new()
                    .item(PopupItem::new("default-theme", tr("Default")).checked(current.is_empty()))
                    .items(
                        surface
                            .names(dark)
                            .map(|name| PopupItem::new(name, name).checked(name == current)),
                    );
                tx.popup_menu(menu, key, move |s: &mut State, pick, tx| {
                    if let Some(name) = pick {
                        let name = if name == "default-theme" { "" } else { name };
                        s.act(Action::PickTheme(surface, dark, name.into()), tx)
                    }
                })
            },
        );
        group = group.child(line(t, tr(title), "", choice));
    }
    body.child(section(t, tr("Theme"))).child(group)
}

pub(super) fn preview(m: &Model, t: Theme, surface: Surface, size: f32) -> El {
    let dark = m.settings.preview_dark.unwrap_or(t.dark);
    let sample = Theme::new(dark).settings();
    let mut source = String::new();
    let mut spans = vec![];
    let mut add = |part: &str, ink: Color| {
        let start = source.len();
        source.push_str(part);
        spans.push(rune::Span::new(start, source.len()).color(ink))
    };
    let mut card = card(sample).padding(22.);
    let (key, switch, background, weight) = match surface {
        Surface::Editor => {
            use rune_kit::syntax::Syntax::*;
            let p = m.prefs.code_colors(dark);
            let syntax = p.syntax(sample.kit());
            for (text, kind) in [
                ("// Greets every reviewer once.\n", Comment),
                ("struct", Keyword),
                (" ", Punctuation),
                ("Greeter", Type),
                (" {\n    ", Punctuation),
                ("let", Keyword),
                (" limit = ", Punctuation),
                ("42", Number),
                ("\n    ", Punctuation),
                ("func", Keyword),
                (" ", Punctuation),
                ("greet", Function),
                ("(_ name: ", Punctuation),
                ("String", Type),
                (") -> ", Punctuation),
                ("String", Type),
                (" {\n        ", Punctuation),
                ("return", Keyword),
                (" ", Punctuation),
                ("\"Hello, \\(name) 👋\"", String),
                ("\n    }\n}", Punctuation),
            ] {
                add(text, syntax.color(kind))
            }
            (
                "settings-editor-preview",
                "settings-editor-preview-appearance",
                p.background(),
                400.,
            )
        }
        Surface::Terminal => {
            let p = m.prefs.terminal_colors(dark);
            for (text, slot) in [
                ("~/Workspace/cascade", Some(4)),
                (" on ", None),
                ("main", Some(5)),
                (" ✔\n❯ ", Some(2)),
                ("git status --short\n", None),
                (" M ", Some(1)),
                ("macos/Theme/CodeThemes.swift\n", None),
                ("?? ", Some(3)),
                ("macos/Scenes/Settings/SettingsPreview.swift\n", None),
                ("❯ ", Some(2)),
                ("cargo test\ntest result: ", None),
                ("ok", Some(10)),
                (". 42 passed; ", None),
                ("0 failed", Some(8)),
            ] {
                add(text, slot.map_or_else(|| p.ink(), |i| p.slot(i)))
            }
            (
                "settings-terminal-preview",
                "settings-terminal-preview-appearance",
                p.background(),
                m.prefs.terminal_weight(),
            )
        }
    };
    let control = SegmentedControl::new(&[tr("Light"), tr("Dark")], Some(usize::from(dark)))
        .key(switch)
        .label(tr("Preview appearance"))
        .icon_only(true)
        .segment_size(26., 24.)
        .segment_key(0, "preview-light")
        .segment_key(1, "preview-dark")
        .help(0, tr("Light"))
        .help(1, tr("Dark"))
        .icon_with(0, |ink| glyph("sun", 14., ink))
        .icon_with(1, |ink| glyph("moon", 14., ink))
        .on_pick(|s: &mut State, i, tx| s.act(Action::PreviewDark(i == 1), tx))
        .build(sample.kit());
    let font = TextStyle::new(size, weight)
        .family(m.prefs.code_family(surface == Surface::Terminal))
        .lh(size * 1.4);
    // At large font sizes the first sample line reaches the preview switch.
    if size > 17. {
        card = card.pt(36.)
    }
    card = card.key(key).fill(background).child(
        rune::rich(source, spans)
            .font(font)
            .w_full()
            .wrap_anywhere(),
    );
    if surface == Surface::Terminal {
        let p = m.prefs.terminal_colors(dark);
        card = card.child(
            row()
                .gap(3.)
                .children((0..16).map(|i| el().size(16., 10.).radius(3.).fill(p.slot(i)))),
        )
    }
    card.child(control.pin(None, Some(18.), Some(18.), None))
}
