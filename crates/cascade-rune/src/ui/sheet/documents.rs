use super::*;
pub(super) fn view(m: &Model, t: Theme, height: f32) -> El {
    let mut list = col().w_full().gap(6.);
    for path in m.work.open_files.iter().filter(|p| m.work.modified(p)) {
        list = list.child(label(path, 13., 440., t.ink).wrap_anywhere())
    }
    panel(t, Sheet::Documents, tr("Unsaved Changes"), 414., false)
        .padding(20.)
        .gap(12.)
        .child(label(tr("Save changes to these files?"), 16., 600., t.ink))
        .child(
            col()
                .key("unsaved")
                .w_full()
                .scroll(ScrollSpec::default())
                .h((m
                    .work
                    .open_files
                    .iter()
                    .filter(|p| m.work.modified(p))
                    .count() as f32
                    * 23.)
                    .clamp(44., (height - 290.).clamp(68., 170.)))
                .child(list),
        )
        .child(
            label(
                tr("Discard All permanently removes the edits listed above."),
                12.,
                420.,
                t.muted,
            )
            .wrap(),
        )
        .child(alert(m, t))
        .child(
            row()
                .w_full()
                .gap(8.)
                .child(t.button(
                    tr("Discard All"),
                    Action::Document(crate::documents::Command::DiscardAll),
                ))
                .child(flex())
                .child(t.button(tr("Cancel"), Action::Show(Sheet::Closed)))
                .child(t.primary(
                    tr("Save All"),
                    Action::Document(crate::documents::Command::SaveAll),
                )),
        )
}
