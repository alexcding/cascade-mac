//! Schedule choices use the same draft as the text fields. Keep unusual
//! values from existing files selectable until the user changes them.
use super::*;
use crate::automation::Param;

fn set(f: &Param, text: &str) -> Action {
    Pipeline(Set(f.key.clone(), text.to_owned()))
}
fn pair(t: Theme, f: &Param, key: &str, a: (&str, &str), b: (&str, &str)) -> El {
    let one = format!("{key}-{}", a.0);
    let two = format!("{key}-{}", b.0);
    t.segments(
        key,
        usize::from(f.edit.text == b.0),
        &[(&one, a.1, set(f, a.0)), (&two, b.1, set(f, b.0))],
    )
    .h(30.)
}
fn days(t: Theme, f: &Param) -> El {
    let mut group = row().center_y().gap(4.);
    let days = f
        .edit
        .text
        .split(',')
        .filter_map(|d| d.trim().parse::<usize>().ok())
        .collect::<Vec<_>>();
    for (i, name) in [
        tr("Monday"),
        tr("Tuesday"),
        tr("Wednesday"),
        tr("Thursday"),
        tr("Friday"),
        tr("Saturday"),
        tr("Sunday"),
    ]
    .into_iter()
    .enumerate()
    {
        let selected = days.contains(&(i + 1));
        let next = (1..=7)
            .filter(|n| days.contains(n) != (*n == i + 1))
            .map(|n| n.to_string())
            .collect::<Vec<_>>()
            .join(", ");
        let node = row()
            .size(27., 26.)
            .center()
            .radius(6.)
            .fill(if selected {
                t.accent.alpha(0.16)
            } else {
                t.hover
            })
            .hover(t.selected)
            .press_scale(0.955)
            .child(label(
                day_letter(name),
                12.,
                520.,
                if selected { t.accent } else { t.ink },
            ));
        group = group.child(
            click(node, name, set(f, &next))
                .help(name)
                .key(format!("automation-day-{}", i + 1))
                .a11y_selected(selected),
        );
    }
    group
}
/// One letter for a weekday. Chinese names differ in their last one, "星期一", others in the first.
fn day_letter(name: &str) -> &str {
    let mut letters = name.char_indices();
    if name.starts_with(['星', '週', '周']) {
        return letters.next_back().map_or(name, |(i, _)| &name[i..]);
    }
    letters.nth(1).map_or(name, |(i, _)| &name[..i])
}
#[test]
fn a_weekday_is_one_letter_in_any_language() {
    for (name, letter) in [("Monday", "M"), ("Понедельник", "П"), ("月曜日", "月"), ("星期二", "二"), ("", "")] {
        assert_eq!(day_letter(name), letter)
    }
}
fn time(t: Theme, f: &Param) -> El {
    let (hour, minute) = f.edit.text.split_once(':').unwrap_or(("09", "00"));
    let choices = |hours: bool| {
        (0..if hours { 24 } else { 60 })
            .map(|n| {
                let choice = format!("{n:02}");
                let time = if hours {
                    format!("{choice}:{minute}")
                } else {
                    format!("{hour}:{choice}")
                };
                let checked = time == f.edit.text;
                (choice, Set(f.key.clone(), time), checked)
            })
            .collect::<Vec<_>>()
    };
    row()
        .gap(4.)
        .center_y()
        .child(menu(t, "automation-time", hour, choices(true)).label(tr("Hour")))
        .child(menu(t, "automation-minute", minute, choices(false)).label(tr("Minute")))
}
fn numeric(t: Theme, f: &Param, key: &str, mut values: Vec<(i64, String)>) -> El {
    let current = &f.edit.text;
    if let Ok(raw) = current.parse()
        && !values.iter().any(|(v, _)| *v == raw)
    {
        values.push((raw, current.clone()));
    }
    let title = values
        .iter()
        .find(|(n, _)| n.to_string() == *current)
        .map_or(current.clone(), |(_, s)| s.clone());
    let items = values
        .into_iter()
        .map(|(n, title)| {
            let value = n.to_string();
            let picked = value == *current;
            (title, Set(f.key.clone(), value), picked)
        })
        .collect();
    menu(t, key, &title, items)
}
pub(super) fn choice(t: Theme, d: &Draft, f: &Param) -> Option<El> {
    let options = |v: &[(i64, &str)]| v.iter().map(|(i, s)| (*i, (*s).to_owned())).collect();
    let (title, node) = match f.key.as_str() {
        "/schedule/days" => (tr("Days"), days(t, f)),
        "/schedule/workspace" => (
            tr("Workspace"),
            pair(
                t,
                f,
                "automation-workspace",
                ("new", tr("New run")),
                ("worktree", tr("Worktree")),
            ),
        ),
        "/schedule/session" => (
            tr("Session"),
            pair(
                t,
                f,
                "automation-session",
                ("fresh", tr("Fresh")),
                ("reuse", tr("Reuse")),
            ),
        ),
        "/schedule/time" => (
            if d.value("/schedule/repeat") == "hours" {
                tr("Starting at")
            } else {
                tr("Time")
            },
            time(t, f),
        ),
        "/schedule/graceMinutes" => (
            tr("Grace"),
            numeric(
                t,
                f,
                "automation-grace",
                options(&[
                    (0, tr("Don’t catch up")),
                    (15, tr("15 minutes")),
                    (60, tr("1 hour")),
                    (240, tr("4 hours")),
                    (720, tr("12 hours")),
                    (1440, tr("1 day")),
                ]),
            ),
        ),
        "/schedule/precheckTimeout" => (
            tr("Timeout"),
            numeric(
                t,
                f,
                "automation-timeout",
                options(&[
                    (15, tr("15 sec")),
                    (30, tr("30 sec")),
                    (60, tr("1 min")),
                    (300, tr("5 min")),
                    (600, tr("10 min")),
                ]),
            ),
        ),
        "/schedule/everyHours" => (
            tr("Every"),
            numeric(
                t,
                f,
                "automation-every-hours",
                (1..=24)
                    .map(|i| {
                        (
                            i,
                            if i == 1 {
                                tr("Every hour").into()
                            } else {
                                trf("Every %@ hours", &[&i])
                            },
                        )
                    })
                    .collect(),
            ),
        ),
        _ => return None,
    };
    Some(
        row()
            .w_full()
            .center_y()
            .gap(6.)
            .child(label(title, 12.5, 490., t.muted))
            .child(flex())
            .child(node),
    )
}
