use super::*;
use crate::voice::Command;
pub(super) fn view(s: &State, t: Theme) -> El {
    let v = &s.voice;
    let mut panel = panel(t, Sheet::Voice, tr("Voice Control"), 392., false)
        .padding(20.)
        .gap(14.)
        .child(label(tr("Voice Control"), 16., 620., t.ink));
    let idle = v.pending.is_none() && v.until.is_none();
    if idle {
        let mut modes = vec![("command", tr("Command"), Action::Voice(Command::Dictate(false)))];
        if s.model.page.workspace() {
            modes.push(("dictate", tr("Dictate"), Action::Voice(Command::Dictate(true))))
        }
        modes.push(("talk", tr("Live"), Action::Voice(Command::Talk)));
        panel = panel.child(t.segments(
            tr("Mode"),
            if v.talk {
                modes.len() - 1
            } else {
                usize::from(v.dictate)
            },
            &modes,
        ))
    }
    let description = if v.pending.is_some() {
        tr("Waiting for Codex…")
    } else if v.until.is_some() {
        tr("Recording… Audio is sent to Codex when you finish or after 60 seconds.")
    } else if v.talk && s.model.prefs.voice_other_apps {
        tr("Start Call streams audio to Codex, even when you switch apps. Say “Mouse, click here” or “Keyboard, type” followed by text. Mute or end the call to stop.")
    } else if v.talk {
        tr("Start Call streams microphone audio to Codex. Say “open Files”, “open” and a session name, or “dictate” and your draft. Leaving this window mutes the microphone.")
    } else if v.dictate {
        tr("Send up to 60 seconds of audio to Codex. The transcript goes into your draft for review.")
    } else if cfg!(target_os = "macos") {
        tr("Record one command or Listen for successive phrases while Cascade is active. Codex gets speech, session names and reminders. Nearby voices can trigger commands. Stop at any time.")
    } else {
        tr("Ask to open a session or set a reminder. Codex receives your audio, session names and open reminders when you finish or after 60 seconds.")
    };
    panel = panel.child(label(description, 13., 430., t.muted).wrap());
    if idle && !v.talk && !v.dictate && !s.voice_tasks.open.is_empty() {
        let mut rows = col()
            .w_full()
            .h((s.voice_tasks.open.len() as f32 * 44.).min(92.))
            .scroll(ScrollSpec::default())
            .key("voice-reminders");
        for reminder in &s.voice_tasks.open {
            rows = rows.child(
                row()
                    .key(format!("voice-reminder-{}", reminder.number))
                    .w_full()
                    .h(44.)
                    .center_y()
                    .gap(6.)
                    .child(
                        col()
                            .grow(1.)
                            .min_w(0.)
                            .child(
                                label(&reminder.title, 13., 520., t.ink)
                                    .truncate()
                                    .help(&reminder.title),
                            )
                            .child(
                                label(reminder.label(), 12., 430., t.muted)
                                    .truncate()
                                    .help(&reminder.note),
                            ),
                    )
                    .child(
                        t.button(
                            if reminder.fired && !reminder.following() {
                                tr("Dismiss")
                            } else {
                                tr("Stop")
                            },
                            Action::Voice(Command::StopTasks(Some(reminder.number))),
                        )
                        .key(format!("stop-reminder-{}", reminder.number)),
                    ),
            );
        }
        panel = panel.child(rows);
    }
    if !v.note.is_empty() {
        panel = panel.child(
            col()
                .key("voice-result")
                .w_full()
                .scroll(ScrollSpec::default())
                .h(82.)
                .child(label(&v.note, 13., 420., t.ink).wrap_anywhere()),
        )
    }
    let mut controls = row().w_full().gap(8.).child(flex()).child(
        t.button(tr("Cancel"), Action::Voice(Command::Cancel))
            .key("voice-cancel"),
    );
    if idle && v.talk {
        controls = controls.child(
            t.primary(tr("Start Call"), Action::Voice(Command::StartCall))
                .key("start-call"),
        )
    } else if idle {
        if !v.dictate && cfg!(target_os = "macos") {
            controls = controls.child(
                t.button(tr("Listen"), Action::Voice(Command::Listen))
                    .key("voice-listen"),
            );
        }
        controls = controls.child(
            t.primary(tr("Record"), Action::Voice(Command::Record))
                .key("voice-record"),
        )
    }
    if v.until.is_some() {
        controls = controls.child(
            t.primary(tr("Finish"), Action::Voice(Command::Finish))
                .key("voice-finish"),
        )
    }
    panel.child(alert(&s.model, t)).child(controls)
}
