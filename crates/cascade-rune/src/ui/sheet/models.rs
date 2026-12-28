//! Shared model list for starting a session and switching a running one.
use super::*;

pub(in crate::ui) fn start_models(m: &Model, t: Theme, width: f32, sidebar: f32) -> El {
    let inset = ((width - sidebar - 810.).max(0.) * 0.5 + 65.).min((width - 310.).max(0.));
    row()
        .absolute(0., 0.)
        .w_full()
        .h_full()
        .child(flex())
        .child(
            col()
                .h_full()
                .pr(inset)
                .pb(67.)
                .child(flex())
                .child(models(m, t)),
        )
}

const AGENTS: [(&str, &str, Agent); 3] = [
    ("start-tab-codex", "Codex", Agent::Codex),
    ("start-tab-claude", "Claude Code", Agent::Claude),
    ("start-tab-shell", "Shell only", Agent::Shell),
];

fn agents(f: &Form) -> &'static [(&'static str, &'static str, Agent)] {
    if f.sheet == Sheet::Chat {
        &AGENTS[..2]
    } else {
        &AGENTS
    }
}

fn cycle_tab(f: &Form, back: bool) -> Action {
    let tabs = agents(f);
    let index = if f.chooser.starred {
        0
    } else {
        1 + tabs
            .iter()
            .position(|(_, _, a)| *a == f.agent)
            .unwrap_or_default()
    };
    let next = (index + if back { tabs.len() } else { 1 }) % (tabs.len() + 1);
    if next == 0 {
        Action::StarredModels
    } else {
        Action::Agent(tabs[next - 1].2)
    }
}

fn tabs(f: &Form, t: Theme) -> El {
    let tab = |key: &str, name: &str, icon: El, selected: bool, action: Action| {
        let mut button = row()
            .key(key)
            .size(32., 28.)
            .center()
            .radius(7.)
            .help(name)
            .a11y_selected(selected)
            .hover(t.hover)
            .child(icon);
        if selected {
            button = button.child(
                el().absolute(6., 30.)
                    .size(20., 2.)
                    .radius(1.)
                    .fill(t.accent),
            )
        }
        click(button, name, action)
    };
    let mut tabs = row().w_full().px(8.).h(36.).gap(2.).center_y().child(tab(
        "start-tab-starred",
        tr("Starred"),
        glyph("star", 15., t.ink),
        f.chooser.starred,
        Action::StarredModels,
    ));
    for &(key, name, agent) in agents(f) {
        let name = tr(name);
        let icon = if agent == Agent::Shell {
            glyph("tool-terminal", 16., t.ink)
        } else {
            symbols::agent(agent.provider(), t)
        };
        tabs = tabs.child(tab(
            key,
            name,
            icon,
            !f.chooser.starred && f.agent == agent,
            Action::Agent(agent),
        ));
    }
    tabs
}

fn pick(s: &mut State, tx: &mut Tx, agent: Agent, preset: Option<menu::Preset>) {
    if s.model.form.chooser.open {
        s.act(Action::StartChoice(agent, preset), tx)
    } else if s.model.form.sheet == Sheet::PickModel
        && let Some(p) = preset
    {
        s.act(Action::Model(p.slug), tx);
        s.act(Action::Submit, tx)
    }
}

pub(super) fn models(m: &Model, t: Theme) -> El {
    let f = &m.form;
    let starting = f.start();
    let starred = starting && f.chooser.starred;
    let agent = if starting {
        f.agent.provider()
    } else {
        m.model_provider()
    };
    let terminal = if starting {
        f.sheet == Sheet::Task
    } else {
        m.task().is_some()
    };
    let current = starting.then(|| m.start_selection(f.agent)).flatten();
    let search = text_input(&f.chooser.filter, TextStyle::new(13., 400.))
        .w_full()
        .h(34.)
        .pt(9.)
        .single_line()
        .autofocus()
        .placeholder(
            if starred {
                tr("Search starred…")
            } else {
                tr("Search models…")
            },
            t.muted,
        )
        .color(t.ink)
        .key("model-search")
        .label(tr("Search models…"))
        .on_edit(|s: &mut State| &mut s.model.form.chooser.filter)
        .on_input_change(|s: &mut State, tx| {
            s.model.form.chooser.highlighted = None;
            tx.scroll_to_instant("models", 0., 0.);
        });
    let mut rows = col().w_full().padding(4.).gap(1.);
    let q = f.chooser.filter.text.trim().to_lowercase();
    let mut count = 0;
    let mut choices = Vec::new();
    let shell = starting && terminal && f.agent == Agent::Shell && !starred;
    let default = tr("Default");
    let show_default = starting && terminal && !starred && !shell && q.is_empty();
    if show_default {
        let mut line = row()
            .key("start-default")
            .w_full()
            .h(28.)
            .px(8.)
            .radius(shape::FIELD)
            .center_y()
            .hover(t.hover)
            .child(label(default, 13., 440., t.ink))
            .child(flex());
        if current.is_none() || f.chooser.highlighted == Some(0) {
            line = line.fill(t.selected)
        }
        rows = rows.child(click(line, default, Action::StartChoice(f.agent, None)));
        choices.push((f.agent, None, "start-default".to_string()));
    }
    let mut entries = Vec::new();
    if starred {
        for p in &m.prefs.presets {
            if let Some(driver) = Agent::for_provider(&p.provider)
                && (terminal || driver == f.agent)
            {
                let row = f
                    .catalog(driver)
                    .iter()
                    .find(|v| p.matches_model(v))
                    .unwrap_or(&Value::Null);
                entries.push((driver, row, p.clone()));
            }
        }
    } else {
        for v in f.catalog(f.agent) {
            let preset = if starting {
                let mut p = menu::Preset::new(agent, field(v, "slug"));
                if let Some(c) = &current {
                    p.effort.clone_from(&c.effort);
                }
                if !p.listed(v)
                    || (p.effort.is_empty() && current.as_ref().is_none_or(|c| c.slug != p.slug))
                {
                    p.effort = field(v, "defaultEffort").into();
                    if !p.listed(v) {
                        p.effort.clear()
                    }
                }
                p
            } else {
                m.picker_preset(v)
            };
            entries.push((f.agent, v, preset));
        }
    }
    for (driver, v, preset) in entries {
        let id = v["slug"].as_str().unwrap_or(&preset.slug);
        let title = v["name"].as_str().unwrap_or(id);
        let mut choice = preset.clone();
        choice.slug = id.to_string();
        let available = !starred || choice.listed(v);
        if !title.to_lowercase().contains(&q)
            && !id.to_lowercase().contains(&q)
            && !field(v, "alias").to_lowercase().contains(&q)
        {
            continue;
        }
        let selected = if starting {
            current.as_ref() == Some(&choice)
        } else {
            id == f.model.text
        };
        let highlight = available && f.chooser.highlighted == Some(choices.len());
        if available {
            choices.push((driver, Some(choice.clone()), format!("model-{count}")));
        }
        let mut line = row()
            .h(28.)
            .grow(1.)
            .min_w(0.)
            .radius(shape::FIELD)
            .continuous_corners()
            .px(8.)
            .gap(8.)
            .center_y()
            .hover(t.hover);
        if highlight || (starting && selected) {
            line = line.fill(t.selected)
        }
        if starred {
            line = line.child(symbols::agent(&preset.provider, t))
        }
        line = line.child(label(title, 13., 440., t.ink).min_w(0.).grow(1.).truncate());
        if !starting && selected {
            line = line.child(glyph("check", 14., t.ink))
        }
        if starred {
            if !available {
                let loading = m.requests.pending.contains_key(&Read::StartModels(driver))
                    || m.requests.pending.contains_key(&Read::Models);
                line = line.child(label(
                    if loading { tr("Loading…") } else { tr("Unavailable") },
                    12.,
                    400.,
                    t.muted,
                ));
            } else if let Some((_, title)) =
                menu::efforts(v).find(|(level, _)| *level == preset.effort)
            {
                line = line.child(label(title, 12., 400., t.muted));
            }
            if let Some(key) = m
                .prefs
                .shortcuts
                .get(&preset.title())
                .and_then(|s| s.parse::<rune::Shortcut>().ok())
            {
                line = line.child(label(key.menu_display(), 10., 500., t.muted));
            }
        }

        let saved = if starting && !starred {
            m.prefs
                .presets
                .iter()
                .any(|p| p.provider == preset.provider && p.matches_model(v))
        } else {
            m.prefs.presets.contains(&preset)
        };
        let mut effort = el();
        if !starting && menu::efforts(v).next().is_some() {
            let key = format!("model-effort-{count}");
            let title = menu::efforts(v)
                .find(|(id, _)| *id == preset.effort)
                .map(|(_, name)| name)
                .unwrap_or(tr("Default"));
            let menu = PopupMenu::picker(
                std::iter::once(("", tr("Default"))).chain(menu::efforts(v)),
                &preset.effort,
            );
            let choice = preset.clone();
            effort = row()
                .key(key.clone())
                .role("button")
                .label(tr("Reasoning effort"))
                .hit()
                .focusable(true)
                .h(26.)
                .px(7.)
                .gap(4.)
                .center_y()
                .radius(6.)
                .hover(t.hover)
                .child(label(title, 12., 450., t.muted))
                .child(glyph("down", 10., t.muted))
                .on_press(move |_: &mut State, tx: &mut Tx| {
                    let choice = choice.clone();
                    tx.popup_menu(menu.clone(), key.clone(), move |s: &mut State, pick, tx| {
                        if let Some(level) = pick {
                            s.act(Action::ModelEffort(choice.clone(), level.to_string()), tx)
                        }
                    })
                });
        }
        let line = line.label(title);
        let star = el()
            .key(format!("model-star-{count}"))
            .size(26., 26.)
            .radius(6.)
            .center()
            .role("button")
            .label(if saved {
                tr("Remove Preset")
            } else {
                tr("Save preset")
            })
            .hit()
            .focusable(true)
            .hover(t.hover)
            .a11y_selected(saved)
            .child(glyph("star", 15., if saved { t.accent } else { t.muted }))
            .on_press(move |s: &mut State, tx: &mut Tx| {
                s.act(Action::TogglePreset(preset.clone()), tx)
            });
        rows = rows.child(
            row()
                .w_full()
                .center_y()
                .child(
                    line.key(format!("model-{count}"))
                        .role("button")
                        .focusable(true)
                        .hit()
                        .a11y_selected(selected)
                        .disabled(!available)
                        .on_press(move |s: &mut State, tx: &mut Tx| {
                            pick(s, tx, driver, Some(choice.clone()))
                        }),
                )
                .child(effort)
                .child(star),
        );
        count += 1;
    }
    let search = search.on_key_preview(move |s: &mut State, k, tx| {
        let f = &mut s.model.form;
        let len = choices.len();
        let highlight = f.chooser.highlighted.filter(|i| *i < len);
        match k.key {
            Key::Tab if starting => {
                let action = cycle_tab(f, k.mods.shift);
                s.act(action, tx);
            }
            Key::Down | Key::Up if len > 0 => {
                let next = if k.key == Key::Down {
                    highlight.map_or(0, |i| (i + 1) % len)
                } else {
                    (highlight.unwrap_or(0) + len - 1) % len
                };
                f.chooser.highlighted = Some(next);
                tx.scroll_into_view(choices[next].2.clone());
                tx.instant();
            }
            Key::Enter => {
                if let Some((driver, choice, _)) = choices.get(highlight.unwrap_or(0)) {
                    pick(s, tx, *driver, choice.clone());
                }
            }
            _ => return false,
        }
        true
    });
    if count == 0 {
        rows = rows.child(
            label(
                if shell {
                    tr("A shell has no model to choose.")
                } else if m.requests.pending.contains_key(&Read::Models)
                    || m.requests
                        .pending
                        .keys()
                        .any(|r| matches!(r,Read::StartModels(a) if starred || *a==f.agent))
                {
                    tr("Loading models…")
                } else if starred && q.is_empty() {
                    tr("Star a model to pin it here with its effort.")
                } else if starting && terminal && !starred && q.is_empty() {
                    tr("No models available. The agent will use its default.")
                } else {
                    tr("No matching models")
                },
                12.,
                440.,
                t.muted,
            )
            .w_full()
            .wrap()
            .padding(10.),
        )
    }
    let h = ((count + usize::from(show_default)) as f32 * 29. + 8.).clamp(80., 220.);
    let mut card = panel(t, Sheet::PickModel, tr("Choose Model"), 300., true)
        .child(if starting {
            tabs(f, t)
        } else {
            row()
                .w_full()
                .h(36.)
                .px(12.)
                .gap(8.)
                .center_y()
                .child(symbols::agent(agent, t))
                .child(label(
                    if agent == "claudeAgent" {
                        "Claude Code"
                    } else {
                        "Codex"
                    },
                    13.,
                    550.,
                    t.ink,
                ))
        })
        .child(rule(t))
        .child(
            row()
                .w_full()
                .px(12.)
                .gap(8.)
                .center_y()
                .child(glyph("magnifying-glass", 15., t.muted))
                .child(search),
        )
        .child(rule(t))
        .child(scroll("models").min_h(h).max_h(h).child(rows));
    if starting
        && let Some(p) = current
        && let Some(v) = f.catalog(f.agent).iter().find(|v| v["slug"] == p.slug)
        && let Some(slider) = effort_slider(f, t, p, v)
    {
        card = card.child(rule(t)).child(slider);
    }
    if !starting
        && !terminal
        && f.models.is_empty()
        && !m.requests.pending.contains_key(&Read::Models)
    {
        card = card.child(
            row()
                .w_full()
                .padding(8.)
                .gap(6.)
                .child(col().min_w(0.).grow(1.).child(input(
                    t,
                    "model",
                    "Model ID",
                    |f| &mut f.model,
                    &f.model,
                )))
                .child(t.button(tr("Apply"), Action::Submit)),
        )
    }
    if !starting && !m.error.is_empty() {
        card = card.child(alert(m, t).padding(8.))
    }
    card
}

// The card is 300 points wide with ten points of inset on both sides.
// Keep intermediate drag positions local. Only the release saves a preference.
fn effort_slider(f: &Form, t: Theme, preset: menu::Preset, v: &Value) -> Option<El> {
    const WIDTH: f32 = 280.;
    const THUMB: f32 = 28.;
    let levels: Vec<_> = menu::efforts(v).collect();
    let last = levels.len().checked_sub(1)?;
    let default = v["defaultEffort"]
        .as_str()
        .unwrap_or_else(|| field(v, "defaultReasoningEffort"));
    let level = if preset.effort.is_empty() {
        default
    } else {
        &preset.effort
    };
    let index = levels
        .iter()
        .position(|(id, _)| *id == level)
        .unwrap_or_default();
    let shown = f.chooser.dragging.unwrap_or(index).min(last);
    let left = |i: usize| (WIDTH - THUMB) * i as f32 / last.max(1) as f32;
    let agent = f.agent;
    let reset = click(
        row()
            .key("start-effort-reset")
            .size(24., 24.)
            .center()
            .radius(6.)
            .hover(t.hover)
            .child(glyph("arrow-rotate-counter-clockwise", 13., t.muted)),
        tr("Reset to defaults"),
        Action::StartEffort(agent, preset.clone().with_effort("")),
    )
    .help(tr("Reset to defaults"))
    .disabled(level == default)
    .opacity(if level == default { 0.35 } else { 1. });
    let heading = row()
        .w_full()
        .h(24.)
        .center_y()
        .child(el().w(24.))
        .child(flex())
        .child(
            label(levels[shown].1, 12.5, 500., t.accent)
                .min_w(0.)
                .truncate(),
        )
        .child(flex())
        .child(reset);
    let mut track = row()
        .key("start-effort")
        .size(WIDTH, THUMB)
        .role("slider")
        .label(trf("Reasoning effort, %@ (%@ of %@)", &[&levels[shown].1, &(shown + 1), &(last + 1)]))
        .hit()
        .focusable(true)
        .child(
            el().absolute(0., 2.)
                .size(WIDTH, 24.)
                .radius(12.)
                .fill(t.ink.alpha(0.14)),
        )
        .child(
            el().absolute(0., 2.)
                .size(left(shown) + THUMB, 24.)
                .radius(12.)
                .fill(t.accent)
                .animated_changes(),
        );
    for i in 0..=last {
        track = track.child(
            el().absolute(left(i) + 12., 12.)
                .size(4., 4.)
                .radius(2.)
                .fill(if i <= shown {
                    Color::WHITE.alpha(0.75)
                } else {
                    t.ink.alpha(0.35)
                }),
        );
    }
    let ids: Vec<_> = levels.into_iter().map(|(id, _)| id.to_string()).collect();
    let adjust = preset.clone();
    let keys = ids.clone();
    track = track
        .child(
            el().absolute(left(shown), 0.)
                .size(THUMB, THUMB)
                .radius(14.)
                .fill(Color::WHITE)
                .border(0.7, t.rule)
                .animated_changes(),
        )
        .on_key_preview(move |s: &mut State, k, tx| {
            let next = match k.key {
                Key::Left | Key::Down => index.saturating_sub(1),
                Key::Right | Key::Up => (index + 1).min(last),
                _ => return false,
            };
            if next != index {
                s.act(
                    Action::StartEffort(agent, adjust.clone().with_effort(&keys[next])),
                    tx,
                );
            }
            true
        })
        .on_drag(move |s: &mut State, d, tx| {
            let next = (((d.x - THUMB / 2.) / (WIDTH - THUMB)).clamp(0., 1.) * last as f32).round()
                as usize;
            if d.phase == rune::Phase::Up || d.escaped {
                s.model.form.chooser.dragging = None;
                if !d.escaped
                    && !d.cancelled
                    && index != next
                    && s.model.start_selection(agent).as_ref() == Some(&preset)
                {
                    s.act(
                        Action::StartEffort(agent, preset.clone().with_effort(&ids[next])),
                        tx,
                    );
                }
            } else {
                s.model.form.chooser.dragging = Some(next);
            }
        });
    Some(
        col()
            .w_full()
            .px(8.)
            .pt(6.)
            .pb(8.)
            .gap(4.)
            .items_center()
            .child(heading)
            .child(track),
    )
}
