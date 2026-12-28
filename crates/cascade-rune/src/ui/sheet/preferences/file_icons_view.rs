use super::*;
use crate::file_icons::{Command, SAMPLES};
const PICKER: &str = "settings-file-icon-theme";
fn choose(m: &Model, tx: &mut Tx) {
    if m.icons.working.is_some() {
        return;
    }
    let mut menu =
        PopupMenu::new().item(PopupItem::new("none", tr("None")).checked(m.icon_id().is_empty()));
    for c in &m.icons.choices {
        menu = menu.item(PopupItem::new(&c.id, &c.label).checked(c.id == m.icon_id()));
    }
    tx.popup_menu(menu, PICKER, |s: &mut State, pick, tx| {
        if let Some(id) = pick {
            let id = if id == "none" { "" } else { id };
            s.act(Action::FileIcons(Command::Choose(id.into())), tx)
        }
    })
}
pub(super) fn section_view(m: &Model, t: Theme, body: El) -> El {
    let icons = &m.icons;
    let busy = icons.working.is_some();
    let selected = icons.choices.iter().find(|c| c.id == m.icon_id());
    let name = selected.map_or(
        if m.icon_id().is_empty() {
            tr("None")
        } else {
            tr("Not installed")
        },
        |c| c.label.as_str(),
    );
    let mut menu = row().center_y().gap(8.).child(
        t.popup(
            PICKER,
            name,
            row()
                .max_w(210.)
                .center_y()
                .gap(8.)
                .h(25.)
                .px(8.)
                .radius(13.)
                .fill(t.hover)
                .child(label(name, 13., 460., t.ink).min_w(0.).shrink().truncate())
                .child(glyph("switch", 13., t.ink)),
            choose,
        )
        .disabled(busy),
    );
    if selected.is_some() {
        menu = menu.child(
            t.push_button(tr("Remove"), Action::FileIcons(Command::Remove), false, busy)
                .key("settings-file-icon-remove"),
        );
    }
    let mut grid = col()
        .key("settings-file-icon-preview")
        .w_full()
        .gap(8.)
        .py(4.);
    for names in SAMPLES.chunks(4) {
        let mut cells = row().w_full().gap(6.);
        for &filename in names {
            cells = cells.child(
                row()
                    .w(0.)
                    .grow(1.)
                    .min_w(0.)
                    .gap(6.)
                    .center_y()
                    .child(symbols::file(m, filename, 16., t))
                    .child(
                        label(filename, 12., 430., t.ink)
                            .help_when_truncated(filename)
                            .min_w(0.)
                            .shrink()
                            .truncate(),
                    ),
            )
        }
        grid = grid.child(cells)
    }
    let input = text_input(&icons.link, TextStyle::new(13., 420.))
        .key("settings-file-icon-link")
        .label(tr("Install file icon theme"))
        .placeholder(tr("VS Code Marketplace or Open VSX link"), t.muted)
        .min_w(0.)
        .grow(1.)
        .single_line()
        .h(28.)
        .px(7.)
        .radius(shape::FIELD)
        .fill(t.control)
        .border(0.8, t.rule)
        .focus_border(t.accent)
        .color(t.ink)
        .on_edit(|s: &mut State| &mut s.model.icons.link)
        .on_submit(|s: &mut State, tx| s.act(Action::FileIcons(Command::Install), tx));
    let install = row()
        .w_full()
        .center_y()
        .gap(9.)
        .child(label(tr("Install"), 13., 450., t.ink))
        .child(input)
        .child(
            t.push_button(
                tr("Install"),
                Action::FileIcons(Command::Install),
                false,
                busy || icons.link.text.trim().is_empty(),
            )
            .key("settings-file-icon-install"),
        );
    let mut content = card(t)
        .child(line(t, tr("Icon theme"), "", menu))
        .child(rule(t))
        .child(grid)
        .child(rule(t))
        .child(install);
    if let Some(note) = icons.working {
        content = content.child(hint(t, note))
    } else if !icons.problem().is_empty() {
        content = content.child(
            label(icons.problem(), 12., 450., t.danger)
                .w_full()
                .wrap_anywhere(),
        )
    }
    body.child(section(t,tr("File Icons"))).child(content).child(hint(t,tr("Cascade includes vscode-icons. Other themes download from Open VSX. Themes available only on the VS Code Marketplace and font-based themes are unsupported.")))
}
