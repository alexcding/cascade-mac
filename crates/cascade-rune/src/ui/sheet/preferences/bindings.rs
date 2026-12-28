use super::*;
use settings::bindings::Edit;

fn key(id: u64) -> String {
    format!("settings-terminal-keybind-{id}")
}

pub(super) fn section_view(m: &Model, t: Theme, body: El) -> El {
    let rows = &m.settings.bindings;
    let mut group = card(t);
    for (id, edit) in &rows.entries {
        let id = *id;
        let input = text_input(edit, TextStyle::new(12., 400.).mono())
            .key(key(id))
            .label(tr("Terminal keybinding"))
            .single_line()
            .min_w(0.)
            .grow(1.)
            .placeholder(tr("key=action"), t.muted)
            .h(28.)
            .px(7.)
            .radius(shape::FIELD)
            .fill(t.control)
            .border(0.8, t.rule)
            .focus_border(t.accent)
            .color(t.ink)
            .on_edit_opt(move |s: &mut State| {
                s.model
                    .settings
                    .bindings
                    .entries
                    .iter_mut()
                    .find(|row| row.0 == id)
                    .map(|row| &mut row.1)
            })
            .on_submit(|s: &mut State, tx| s.act(Action::EditBinding(Edit::Commit), tx));
        let remove = t
            .icon(
                "minus-circle",
                tr("Remove keybind"),
                Action::EditBinding(Edit::Remove(id)),
            )
            .key(format!("remove-keybind-{id}"));
        group = group.child(row().w_full().center_y().gap(8.).child(input).child(remove))
    }
    let add = tap(
        t,
        "settings-terminal-keybind-add",
        tr("Add Keybind"),
        |s, tx| {
            s.act(Action::EditBinding(Edit::Add), tx);
            if let Some((id, _)) = s.model.settings.bindings.entries.last() {
                tx.scroll_to_bottom_instant("preferences-Terminal");
                tx.focus(key(*id), false)
            }
        },
    );
    let reset = t
        .push_button(
            tr("Reset to Defaults"),
            Action::EditBinding(Edit::Reset),
            false,
            m.prefs.terminal_bindings == Default::default() && rows.error.is_none(),
        )
        .key("reset-terminal-keybinds");
    group = group.child(
        row()
            .center_y()
            .w_full()
            .child(add)
            .child(el().grow(1.))
            .child(reset),
    );
    if let Some(error) = rows.error {
        group = group.child(hint(t, error).color(t.danger))
    }
    body.child(section(t,tr("Keybindings"))).child(group)
        .child(hint(t,tr(r"Enter modifiers and a key followed by “=text:” and the text to send. Use \x1b for Escape. The defaults make Shift+Return insert a newline and Shift+Delete clear the line. Press Return to save a row.")))
}
