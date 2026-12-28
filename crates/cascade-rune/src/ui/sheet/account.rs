use super::*;
pub(super) const MOBILE_URL: &str = "https://testflight.apple.com/join/439fh7Tj";
use AccountItem::{Mobile, Settings};

fn choose(s: &mut State, tx: &mut Tx, item: AccountItem) {
    match item {
        Settings => s.act(Action::Show(Sheet::Settings), tx),
        Mobile => {
            s.act(Action::Show(Sheet::Closed), tx);
            let _ = tx.open_url(MOBILE_URL);
        }
    }
}

pub(super) fn view(m: &Model, t: Theme) -> El {
    let action = |item, title: &'static str, symbol: &'static str, key: &'static str| {
        let selected = m.form.account_item == Some(item);
        row()
            .key(key)
            .role("button")
            .label(title)
            .hit()
            .focusable(true)
            .w_full()
            .h(28.)
            .center_y()
            .px(10.)
            .gap(7.)
            .radius(shape::FIELD)
            .fill(if selected {
                t.selected
            } else {
                t.ink.alpha(0.)
            })
            .child(row().w(18.).center().child(glyph(symbol, 16., t.muted)))
            .child(label(title, 13.5, 420., t.ink))
            .on_hover_change(move |s: &mut State, inside, tx| {
                if inside {
                    s.model.form.account_item = Some(item)
                } else if s.model.form.account_item == Some(item) {
                    s.model.form.account_item = None
                }
                tx.instant()
            })
            .on_press(move |s: &mut State, tx: &mut Tx| choose(s, tx, item))
    };
    panel(
        t,
        Sheet::Account,
        tr("Account and usage"),
        m.sidebar - 20.,
        true,
    )
    .padding(5.)
    .focusable(true)
    .autofocus()
    .on_key_preview(|s: &mut State, e, tx| {
        let selected = s.model.form.account_item;
        match e.key {
            Key::Up | Key::Down => {
                s.model.form.account_item = Some(match selected {
                    Some(Settings) => Mobile,
                    Some(Mobile) => Settings,
                    None if e.key == Key::Up => Mobile,
                    None => Settings,
                })
            }
            Key::Enter => {
                if let Some(item) = selected {
                    choose(s, tx, item)
                }
            }
            _ => return false,
        }
        tx.instant();
        true
    })
    .child(action(Settings, tr("Settings…"), "gear", "account-settings"))
    .child(action(Mobile, tr("Get the mobile app"), "iphone", "mobile-app"))
    .child(col().w_full().px(7.).py(4.).child(rule(t)))
    .child(
        row()
            .w_full()
            .px(11.)
            .py(5.)
            .gap(6.)
            .child(indicator(m, t, Agent::Claude, "Claude", t.claude))
            .child(indicator(m, t, Agent::Codex, "Codex", t.codex)),
    )
}

fn indicator(m: &Model, t: Theme, agent: Agent, name: &str, tint: Color) -> El {
    let data = &m.library.usage["agents"][agent.cli()];
    let windows = usage::allowances(data);
    let mut details = name.to_owned();
    for (title, left) in &windows {
        details.push_str(&trf(" · %@ %@%% left", &[&title, &left]))
    }
    let cost = data["usage"]["cost"]
        .as_f64()
        .map(|v| format!("${v:.2} today"));
    if let Some(amount) = &cost {
        details.push_str(&format!(" · {amount}"))
    } else if windows.is_empty() {
        details.push_str(if usage::loading(m) {
            " · Loading usage…"
        } else {
            " · Usage is unavailable"
        })
    }
    let mut cell = row()
        .key(format!("usage-{}", agent.cli()))
        .w(0.)
        .min_w(0.)
        .grow(1.)
        .h(26.)
        .gap(7.)
        .center_y()
        .role("group")
        .label(&details)
        .help(&details);
    let subtitle = if let Some((title, left)) = windows.first() {
        cell = cell.child(ring(t, tint, *left).key(format!("ring-{}", agent.cli())));
        format!("{left}% {title}")
    } else {
        cost.unwrap_or_else(|| "—".into())
    };
    cell.child(
        col()
            .min_w(0.)
            .grow(1.)
            .child(label(name, 12., 510., t.ink).truncate())
            .child(label(subtitle, 11., 400., t.muted).truncate()),
    )
}

// At most one shared vector per integer percentage, created only as needed.
fn ring(t: Theme, tint: Color, left: u8) -> El {
    use std::sync::OnceLock;
    static ARCS: [OnceLock<rune::OwnedIcon>; 101] = [const { OnceLock::new() }; 101];
    let track = el().size(18., 18.).radius(9.).border(2.5, tint.alpha(0.2));
    if left == 0 {
        return track;
    }
    let shape=ARCS[left as usize].get_or_init(||{
        let path=if left==100{
            "M9 1.25 A7.75 7.75 0 1 1 9 16.75 A7.75 7.75 0 1 1 9 1.25".to_string()
        }else{
            let angle=f32::from(left)*std::f32::consts::TAU/100.;
            let x=9.+7.75*angle.sin();
            let y=9.-7.75*angle.cos();
            format!("M9 1.25 A7.75 7.75 0 {} 1 {x:.3} {y:.3}",u8::from(left>50))
        };
        rune::OwnedIcon::svg(format!("allowance-{left}"),format!(r#"<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 18 18"><path d="{path}" stroke="currentColor" stroke-width="2.5" stroke-linecap="round" fill="none"/></svg>"#))
    });
    track.child(rune::icon(shape.clone(), 18.).color(if left <= 10 { t.warn } else { tint }))
}
