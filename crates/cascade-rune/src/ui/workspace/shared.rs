//! Paired composers are siblings of the terminal so an editing key cannot
//! bubble into the PTY. The prompt stays visible along the bottom edge.
use super::*;
use crate::remote::input::Recording;

fn preview(t: Theme, rec: &Recording, terminal: bool) -> El {
    let id = rec.key();
    let model = rec.text.model_id();
    let size = if terminal { 13. } else { 15. };
    let input = text_input(&rec.text, TextStyle::new(size, 400.).lh(size + 4.))
        .key(format!("mobile-recording-{id}"))
        .label(tr("Mobile dictation"))
        .placeholder(
            if rec.editable() {
                tr("Dictating on mobile…")
            } else {
                tr("Transcribing…")
            },
            t.muted,
        )
        .color(t.ink)
        .min_h(22.)
        .w_full()
        .wrap_anywhere()
        .read_only(!rec.editable())
        .on_edit_opt(move |s: &mut State| s.mobile_edit(terminal, id, model))
        .on_submit(|_: &mut State, _| {});
    rune::auto_grow(
        input,
        if terminal { 1 } else { 2 },
        if terminal { 5 } else { 10 },
    )
    .min_w(0.)
    .grow(1.)
}
pub(super) fn chat(s: &State, t: Theme, rec: &Recording) -> El {
    t.composer(
        s,
        voice::Composer::Main,
        preview(t, rec, false),
        row()
            .w_full()
            .h(32.)
            .center_y()
            .gap(6.)
            .child(glyph("iphone", 17., t.muted))
            .child(label(
                if rec.editable() {
                    tr("Dictating on mobile…")
                } else {
                    tr("Transcribing…")
                },
                13.,
                450.,
                t.muted,
            )),
    )
}
pub(super) fn terminal(s: &State, t: Theme, grid: El, shell: &session::Terminal) -> El {
    let mount = shell.mount;
    let mut card = col()
        .w_full()
        .min_w(0.)
        .max_w(496.)
        .gap(6.)
        .padding(12.)
        .fill(t.surface)
        .border(0.6, t.rule)
        .radius(16.)
        .hit();
    let content = row().w_full().center_y().gap(8.);
    if let Some(rec) = s.mobile_recording(true) {
        card = card.child(
            content
                .child(glyph("iphone", 18., t.muted))
                .child(preview(t, rec, true)),
        );
    } else if let Some(line) = s.shared_line() {
        let id = line.text.model_id();
        let input = text_input(&line.text, TextStyle::new(13., 400.).lh(17.))
            .key(format!("shared-line-{mount}"))
            .label(tr("Shared terminal draft"))
            .placeholder(tr("Shared terminal draft"), t.muted)
            .color(t.ink)
            .min_h(22.)
            .w_full()
            .wrap_anywhere()
            .on_edit_opt(move |s: &mut State| s.shared_line_edit(mount, id))
            .on_submit(move |s: &mut State, tx| s.send_line(mount, id, tx));
        let enabled = shell.delivery.is_none() && !line.text.text.trim().is_empty();
        let send = row()
            .size(22., 22.)
            .center()
            .radius(11.)
            .label(tr("Send"))
            .help(tr("Send"))
            .role("button")
            .disabled(!enabled)
            .press_scale(0.94)
            .child(
                row()
                    .size(16., 16.)
                    .center()
                    .radius(8.)
                    .fill(if enabled {
                        t.accent
                    } else {
                        t.muted.alpha(0.5)
                    })
                    .child(glyph("arrow-up", 12., t.surface)),
            )
            .on_press(move |s: &mut State, tx: &mut Tx| s.send_line(mount, id, tx));
        card = card.child(
            content
                .child(rune::auto_grow(input, 1, 5).min_w(0.).grow(1.))
                .child(send),
        );
        if let Some(error) = &line.error {
            card = card.child(label(error, 11., 400., t.danger).w_full())
        }
    } else {
        return grid;
    }
    col().w_full().grow(1.).min_h(0.).child(grid).child(
        row()
            .pin(Some(12.), Some(12.), Some(12.), None)
            .child(flex())
            .child(card),
    )
}
