use super::*;
pub(super) fn allowances(data: &Value) -> Vec<(&str, u8)> {
    let mut out = vec![];
    for (period, title) in [("session", tr("Session")), ("weekly", tr("Week"))] {
        if let Some(left) = tray::remaining(data, period) {
            out.push((title, left))
        }
    }
    if out.is_empty() {
        for scope in list(&data["limits"]["scoped"]) {
            if let Some(left) = tray::allowance(scope) {
                let name = field(scope, "label");
                out.push((if name.is_empty() { tr("Model") } else { name }, left))
            }
        }
    }
    out
}

#[test]
fn prefer_session_then_week_and_fall_back_to_scoped_limits() {
    let mut agent = json!({"limits":{"session":{"usedPct":91},"weekly":{"usedPct":33},"scoped":[{"label":"Fast","usedPct":0},{"usedPct":101}]}});
    assert_eq!(allowances(&agent), [(tr("Session"), 9), (tr("Week"), 67)]);
    agent["limits"]["session"] = Value::Null;
    assert_eq!(allowances(&agent), [(tr("Week"), 67)]);
    agent["limits"]["weekly"] = Value::Null;
    assert_eq!(allowances(&agent), [("Fast", 100), (tr("Model"), 0)]);
}

pub(super) fn loading(m: &Model) -> bool {
    m.requests.pending.contains_key(&Read::Usage)
        || m.library.usage.get("asOf").is_some_and(Value::is_null)
}

fn total(usage: &Value, key: &str) -> f64 {
    let history = list(&usage["history"]);
    if history.is_empty() {
        return usage[key].as_f64().unwrap_or_default();
    }
    history.iter().filter_map(|day| day[key].as_f64()).sum()
}

pub(super) fn overview(m: &Model, t: Theme, width: f32, mut card: El) -> Option<El> {
    let mut found = false;
    for (agent, title) in [(Agent::Claude, "Claude Code"), (Agent::Codex, "Codex")] {
        let data = &m.library.usage["agents"][agent.cli()];
        let windows = allowances(data);
        if windows.is_empty() {
            continue;
        }
        found = true;
        let wide = width >= 700.;
        let narrow = width < 490. || (width < 650. && !list(&data["usage"]["history"]).is_empty());
        let mut line = row()
            .w_full()
            .center_y()
            .gap(if wide { 24. } else { 9. })
            .child(
                row()
                    .w(if wide { 150. } else { 116. })
                    .gap(8.)
                    .center_y()
                    .child(symbols::agent(agent.provider(), t))
                    .child(label(title, 13., 580., t.ink)),
            );
        let mut limits = row().gap(if wide { 24. } else { 12. }).center_y();
        for (name, left) in windows.iter().take(2) {
            let details = trf("%@ %@%% left", &[&name, &left]);
            limits = limits.child(
                row()
                    .min_w(if wide { 96. } else { 0. })
                    .max_w(108.)
                    .label(&details)
                    .help(&details)
                    .gap(7.)
                    .center_y()
                    .child(label(
                        format!("{left}%"),
                        13.,
                        510.,
                        if *left <= 10 { t.warn } else { t.ink },
                    ))
                    .child(label(*name, 13., 420., t.muted).min_w(0.).truncate()),
            );
        }
        let mut group = col()
            .key(format!("dashboard-usage-{}", agent.cli()))
            .w_full()
            .px(16.)
            .py(11.)
            .gap(8.);
        let below = if narrow {
            Some(limits)
        } else {
            line = line.child(limits);
            None
        };
        let usage = &data["usage"];
        if let Some(today) = usage["cost"].as_f64() {
            let mut cost = trf("$%@ today", &[&format!("{:.2}", today)]);
            if !list(&usage["history"]).is_empty() {
                cost.push_str(&trf(" · $%@ 30 days", &[&format!("{:.0}", total(usage, "cost"))]))
            }
            line = line.child(flex()).child(
                label(&cost, 13., 450., t.muted)
                    .min_w(0.)
                    .truncate()
                    .help(&cost),
            )
        }
        group = group.child(line);
        if let Some(limits) = below {
            group = group.child(limits)
        }
        card = card.child(group.border_sides([0., 0., 0.5, 0.], t.rule));
    }
    if found {
        Some(card)
    } else if loading(m) {
        Some(
            card.h(44.)
                .center_y()
                .child(label(tr("Loading usage…"), 12., 430., t.muted).px(16.)),
        )
    } else {
        None
    }
}

fn tokens(n: f64) -> String {
    for (scale, suffix) in [(1e12, "T"), (1e9, "B"), (1e6, "M"), (1e3, "K")] {
        if n >= scale {
            let x = n / scale;
            return if x < 10. {
                format!("{x:.1}{suffix}")
            } else {
                format!("{x:.0}{suffix}")
            };
        }
    }
    format!("{n:.0}")
}
fn marker(percent: f32, notch: El) -> El {
    row()
        .absolute(0., 0.)
        .w_full()
        .h(6.)
        .child(el().grow(percent))
        .child(notch)
        .child(el().grow(100. - percent))
}
fn pace_remaining(seconds: i64, hours: i64) -> Option<f64> {
    (hours > 0 && seconds <= hours * 3600).then(|| seconds.max(0) as f64 / (hours * 36) as f64)
}
#[test]
fn pace_is_absent_for_windows_longer_than_expected() {
    assert_eq!(pace_remaining(9000, 5), Some(50.));
    assert_eq!(pace_remaining(-10, 5), Some(0.));
    assert_eq!(pace_remaining(86400, 5), None);
}
fn window(t: Theme, tint: Color, name: &str, left: u8, limit: &Value, hours: i64) -> El {
    let mut title = row().w_full().center_y().gap(8.).child(
        label(trf("%@ %@%% left", &[&name, &left]), 12., 520., t.ink)
            .min_w(0.)
            .grow(1.)
            .truncate(),
    );
    let mut caption = None;
    let mut pace = None;
    if let Ok(reset) = chrono::DateTime::parse_from_rfc3339(field(limit, "resetsAt")) {
        let seconds = reset.timestamp() - sidebar::now();
        pace = pace_remaining(seconds, hours);
        let mins = seconds / 60;
        if mins > 0 {
            let wait = if mins >= 1440 {
                format!("{}d {}h", mins / 1440, mins % 1440 / 60)
            } else if mins >= 60 {
                format!("{}h {:02}m", mins / 60, mins % 60)
            } else {
                format!("{mins}m")
            };
            title = title.child(label(trf("Resets in %@", &[&wait]), 11., 420., t.muted));
            if let Some(p) = pace {
                let reserve = (f64::from(left) - p).round() as i64;
                caption = Some(if reserve >= 0 {
                    trf("%@%% in reserve · At this pace, lasts until reset", &[&reserve])
                } else {
                    trf("%@%% over pace · At this pace, runs out before reset", &[&-reserve])
                })
            }
        }
    }
    let mut track = row()
        .w_full()
        .h(6.)
        .radius(3.)
        .clip_rounded(3.)
        .fill(t.hover)
        .child(el().h(6.).radius(3.).fill(tint).grow(f32::from(left)))
        .child(el().grow(f32::from(100 - left)));
    for mark in [25., 50., 75.] {
        track = track.child(marker(mark, el().size(2., 6.).fill(t.control)))
    }
    if let Some(p) = pace {
        track = track.child(marker(
            p as f32,
            row()
                .size(7., 6.)
                .center()
                .fill(t.control)
                .label(tr("Pace"))
                .key(format!("pace-{name}"))
                .child(el().size(3., 6.).fill(t.good)),
        ))
    }
    let mut block = col().w_full().gap(4.).child(title).child(track);
    if let Some(caption) = caption {
        block = block.child(label(caption, 11., 420., t.muted).wrap())
    }
    block
}
pub(super) fn details(m: &Model, t: Theme, agent: Agent, data: &Value, mut body: El) -> El {
    let tint = if agent == Agent::Claude {
        t.claude
    } else {
        t.codex
    };
    let mut display = false;
    for (key, name, hours) in [("session", tr("Session"), 5), ("weekly", tr("Weekly"), 168)] {
        if let Some(left) = tray::remaining(data, key) {
            body = body.child(window(t, tint, name, left, &data["limits"][key], hours));
            display = true;
        }
    }
    for scope in list(&data["limits"]["scoped"]) {
        if let Some(left) = tray::allowance(scope) {
            let name = scope["label"].as_str().unwrap_or(tr("Model"));
            body = body.child(window(t, tint, &trf("%@ weekly", &[&name]), left, scope, 168));
            display = true;
        }
    }
    let usage = &data["usage"];
    if let Some(cost) = usage["cost"].as_f64() {
        display = true;
        let stat = |name: &str, value: String| {
            col()
                .w(0.)
                .grow(1.)
                .gap(1.)
                .child(label(name, 11., 430., t.muted))
                .child(label(value, 13., 520., t.ink))
        };
        body = body.child(
            row()
                .w_full()
                .gap(16.)
                .child(stat(tr("Today"), format!("${cost:.2}")))
                .child(stat(tr("30d cost"), format!("${:.2}", total(usage, "cost")))),
        );
        if let Some(latest) = usage["tokens"].as_f64() {
            body = body.child(
                row()
                    .w_full()
                    .gap(16.)
                    .child(stat(tr("Latest tokens"), tokens(latest)))
                    .child(stat(tr("30d tokens"), tokens(total(usage, "tokens")))),
            )
        }
        let days = list(&usage["history"]);
        if days.len() > 1 {
            let peak = days
                .iter()
                .filter_map(|day| day["cost"].as_f64())
                .fold(0.01, f64::max);
            let mut bars = row()
                .key("daily-cost")
                .w_full()
                .h(56.)
                .gap(3.)
                .role("img")
                .label(trf("Daily cost over %@ days, peak $%@", &[&days.len(), &format!("{:.2}", peak)]));
            for day in days {
                let cost = day["cost"].as_f64().unwrap_or_default();
                let hint = trf("%@ · $%@ · %@ tokens", &[&field(day, "date"), &format!("{:.2}", cost), &tokens(day["tokens"].as_f64().unwrap_or_default())]);
                bars = bars.child(
                    col()
                        .w(0.)
                        .grow(1.)
                        .h_full()
                        .help(&hint)
                        .child(flex())
                        .child(
                            el().w_full()
                                .h(((56. * cost / peak) as f32).max(2.))
                                .radius(1.5)
                                .fill(tint.alpha(0.85)),
                        ),
                )
            }
            body = body.child(
                col()
                    .w_full()
                    .gap(2.)
                    .child(row().w_full().child(flex()).child(label(
                        format!("${peak:.0}"),
                        11.,
                        410.,
                        t.muted,
                    )))
                    .child(bars),
            );
        }
        if let Some(model) = usage["topModel"].as_str() {
            body = body.child(label(trf("Top model · %@", &[&model]), 11., 430., t.muted).truncate())
        }
    }
    if !display {
        body = body.child(label(
            if loading(m) {
                tr("Loading usage…")
            } else {
                tr("Usage is unavailable")
            },
            13.,
            410.,
            t.muted,
        ))
    }
    body
}

#[test]
fn month_includes_today_only_once_and_handles_empty_history() {
    let data = json!({"cost":2.5,"tokens":2000,"history":[{"cost":1.25,"tokens":750},{"cost":2.5,"tokens":2000}]});
    assert_eq!(total(&data, "cost"), 3.75);
    assert_eq!(total(&data, "tokens"), 2750.);
    assert_eq!(tokens(total(&data, "tokens")), "2.8K");
    assert_eq!(total(&json!({"cost":4.25,"history":[]}), "cost"), 4.25);
}
