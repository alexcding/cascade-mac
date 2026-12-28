use super::*;
use rune_kit::{ShortcutRecorderState, headless::ShortcutRecorder};
pub(super) fn recorder(
    m: &Model,
    t: Theme,
    name: String,
    key: Option<rune::Shortcut>,
    width: f32,
) -> El {
    let initial = ShortcutRecorderState::new(key);
    let state = m.settings.recorders.get(&name).unwrap_or(&initial);
    let title = name.clone();
    let id = name.clone();
    let current = initial.clone();
    let recording = state.is_recording();
    let rejected = state.rejection().is_some();
    let caps = state.keycaps();
    let text = if caps.is_empty() {
        if recording {
            tr("Press keys…").into()
        } else {
            tr("None").into()
        }
    } else if cfg!(target_os = "macos") {
        caps.join("")
    } else {
        caps.join("+")
    };
    let mut visual = row()
        .min_w(44.)
        .max_w(width)
        .h(24.)
        .px(11.)
        .center()
        .radius(6.)
        .continuous_corners()
        .fill(t.selected)
        .hover(t.ink.alpha(0.14))
        .child(
            label(text, 13., 460., t.ink)
                .truncate()
                .shrink()
                .a11y_hidden(),
        );
    if rejected || recording {
        visual = visual.border(1.5, if rejected { t.danger } else { t.accent });
    }
    let recorder = ShortcutRecorder::new(
        format!("shortcut-{name}"),
        state,
        visual,
        move |s: &mut State| {
            s.model
                .settings
                .recorders
                .entry(id.clone())
                .or_insert_with(|| current.clone())
        },
    )
    .placeholders(tr("None"), tr("Press keys…"))
    .label(menu::shown(&name))
    .on_change(move |s, proposed, tx| {
        if let Some(key) = proposed
            && menu::conflicts(&s.model, &title, key)
        {
            return Err(rune::ShortcutError::Conflict);
        }
        s.act(
            Action::Bind(
                title.clone(),
                proposed.map(ToString::to_string).unwrap_or_default(),
            ),
            tx,
        );
        Ok(())
    })
    .build();

    // Keep the capture path stable when a shortcut is refused. Reparenting
    // the field loses focus between the rejected key and the next chord.
    let mut field = col()
        .w(width)
        .key(format!("shortcut-{name}-field"))
        .gap(4.)
        .child(row().w_full().child(flex()).child(recorder));
    if rejected {
        let note = if state
            .refused()
            .is_some_and(|k| cfg!(target_os = "macos") && !k.modifiers().cmd)
        {
            tr("Include ⌘ to keep terminal shortcuts available.")
        } else {
            tr("This shortcut is reserved or already assigned.")
        };
        field = field.w(width).child(ShortcutRecorder::<State>::error_alert(
            label(note, 11.5, 460., t.danger).wrap().w_full(),
        ));
    }

    let mut controls = row().gap(5.).center_y();
    if m.prefs.shortcuts.contains_key(&name) {
        controls = controls.child(
            t.icon("refresh", tr("Restore Default"), Action::ResetKey(name.clone()))
                .key(format!("restore-{name}")),
        );
    }
    controls.child(field)
}

pub(super) fn view(m: &Model, t: Theme, mut body: El) -> El {
    body = body.child(
        card(t).child(line(
            t,
            tr("Keyboard shortcuts"),
            tr("Click a shortcut, then press the new combination. Delete clears it."),
            t.push_button(
                tr("Restore Defaults"),
                Action::ResetKeys,
                false,
                m.prefs.shortcuts.is_empty(),
            )
            .key("settings-shortcuts-reset"),
        )),
    );
    let mut last = "";
    let mut group = card(t);
    for (name, category, key) in menu::bindings(m) {
        if category != last {
            if !last.is_empty() {
                body = body.child(group);
                group = card(t)
            }
            body = body.child(section(t, tr(category)));
            last = category;
        } else {
            group = group.child(rule(t))
        }
        group = group.child(line(t, &menu::shown(&name), "", recorder(m, t, name.clone(), key, 172.)));
    }
    body = body.child(group);
    for agent in [Agent::Claude, Agent::Codex] {
        body = models(m, t, body, agent);
    }
    body
}

#[derive(Clone, Copy)]
enum PresetField {
    Model,
    Effort,
}

fn preset_picker(t: Theme, key: String, title: &str, old: &menu::Preset, part: PresetField) -> El {
    let old = old.clone();
    row()
        .key(key.clone())
        .h(26.)
        .px(8.)
        .gap(5.)
        .center_y()
        .radius(6.)
        .fill(t.hover)
        .hover(t.selected)
        .hit()
        .focusable(true)
        .role("button")
        .label(title)
        .child(
            label(title, 12.5, 460., t.ink)
                .min_w(0.)
                .grow(1.)
                .truncate(),
        )
        .child(glyph("switch", 12., t.muted))
        .on_press(move |s: &mut State, tx: &mut Tx| {
            let Some(catalog) = s.model.settings.catalogs.get(&old.provider) else {
                return;
            };
            let mut menu = PopupMenu::new();
            let mut choices = HashMap::new();
            let mut add = |id: &str, label: &str, p: menu::Preset| {
                let selected = p == old;
                let enabled = selected || !s.model.prefs.presets.contains(&p);
                choices.insert(id.to_owned(), p);
                PopupItem::new(id, label).checked(selected).enabled(enabled)
            };
            match part {
                PresetField::Model => {
                    for v in catalog {
                        let id = field(v, "slug");
                        let mut p = menu::Preset::new(&old.provider, id).with_effort(&old.effort);
                        if !p.listed(v) {
                            p.effort = field(v, "defaultReasoningEffort").into();
                            if !p.listed(v) {
                                p.effort.clear();
                            }
                        }
                        menu = menu.item(add(id, v["name"].as_str().unwrap_or(id), p));
                    }
                }
                PresetField::Effort => {
                    let Some(model) = catalog.iter().find(|v| v["slug"] == old.slug) else {
                        return;
                    };
                    for (id, label) in std::iter::once(("", tr("Default"))).chain(menu::efforts(model))
                    {
                        menu = menu.item(add(id, label, old.clone().with_effort(id)))
                    }
                }
            }
            let current = old.clone();
            tx.popup_menu(menu, key.clone(), move |s: &mut State, pick, tx| {
                if let Some(choice) = pick.and_then(|id| choices.get(id)) {
                    s.act(Action::EditPreset(current.clone(), choice.clone()), tx)
                }
            })
        })
}

fn add_preset(s: &mut State, tx: &mut Tx, provider: &'static str, anchor: &str) {
    let Some(items) = s.model.settings.catalogs.get(provider) else {
        return;
    };
    let mut menu = PopupMenu::new();
    let mut choices = HashMap::new();
    for (i, item) in items.iter().enumerate() {
        let slug = field(item, "slug");
        let name = item["name"].as_str().unwrap_or(slug);
        let mut option = |id: &str, label: &str| {
            let choice = menu::Preset::new(provider, slug).with_effort(id);
            let saved = s.model.prefs.presets.contains(&choice);
            let key = if id.is_empty() {
                slug.to_string()
            } else {
                format!("effort-{i}-{id}")
            };
            choices.insert(key.clone(), choice);
            PopupItem::new(key, label).checked(saved).enabled(!saved)
        };
        if menu::efforts(item).next().is_some() {
            let levels = PopupMenu::new()
                .item(option("", tr("Default")))
                .items(menu::efforts(item).map(|(id, label)| option(id, label)));
            menu = menu.submenu(name, levels);
        } else {
            menu = menu.item(option("", name))
        }
    }
    tx.popup_menu(menu, anchor.to_owned(), move |s: &mut State, pick, tx| {
        if let Some(id) = pick
            && let Some(choice) = choices.get(id)
            && !s.model.prefs.presets.contains(choice)
        {
            s.act(Action::TogglePreset(choice.clone()), tx)
        }
    })
}

fn models(m: &Model, t: Theme, body: El, agent: Agent) -> El {
    let provider = agent.provider();
    let presets: Vec<_> = m
        .prefs
        .presets
        .iter()
        .filter(|p| p.provider == provider)
        .collect();
    let catalog = m
        .settings
        .catalogs
        .get(provider)
        .map(Vec::as_slice)
        .unwrap_or_default();
    if catalog.is_empty() && presets.is_empty() {
        return body;
    }
    let title = if agent == Agent::Claude {
        tr("Claude Models")
    } else {
        tr("Codex Models")
    };
    let anchor = format!("preset-add-{provider}");
    let add = tap(t, &anchor.clone(), tr("Add Preset…"), move |s, tx| {
        add_preset(s, tx, provider, &anchor)
    })
    .disabled(catalog.is_empty());
    let mut group = card(t).child(line(
        t,
        tr("Model presets"),
        tr("Next Model follows this order. Save different efforts for the same model."),
        add,
    ));
    for (i, &preset) in presets.iter().enumerate() {
        let model = catalog.iter().find(|v| v["slug"] == preset.slug);
        let title = model
            .and_then(|v| v["name"].as_str())
            .unwrap_or(&preset.slug);
        let models = preset_picker(
            t,
            format!("preset-model-{provider}-{i}"),
            title,
            preset,
            PresetField::Model,
        )
        .disabled(catalog.is_empty())
        .min_w(0.)
        .grow(1.);
        let name = if preset.effort.is_empty() {
            tr("Default")
        } else {
            model
                .into_iter()
                .flat_map(menu::efforts)
                .find(|(id, _)| *id == preset.effort)
                .map(|(_, label)| label)
                .unwrap_or(&preset.effort)
        };
        let effort = preset_picker(
            t,
            format!("preset-effort-{provider}-{i}"),
            name,
            preset,
            PresetField::Effort,
        )
        .disabled(
            model.is_none_or(|v| preset.effort.is_empty() && menu::efforts(v).next().is_none()),
        )
        .w(91.);
        let key = m
            .prefs
            .shortcuts
            .get(&preset.title())
            .and_then(|k| k.parse().ok());
        let actions = row()
            .gap(2.)
            .center_y()
            .child(
                t.icon(
                    "arrow-up",
                    tr("Move up"),
                    Action::MovePreset(preset.clone(), -1),
                )
                .disabled(i == 0)
                .size(27., 28.)
                .key(format!("preset-up-{provider}-{i}")),
            )
            .child(
                t.icon(
                    "arrow-down",
                    tr("Move down"),
                    Action::MovePreset(preset.clone(), 1),
                )
                .disabled(i + 1 == presets.len())
                .size(27., 28.)
                .key(format!("preset-down-{provider}-{i}")),
            )
            .child(
                t.icon(
                    "minus-circle",
                    tr("Remove Preset"),
                    Action::TogglePreset(preset.clone()),
                )
                .size(27., 28.)
                .key(format!("preset-remove-{provider}-{i}")),
            );
        group = group.child(rule(t)).child(
            row()
                .w_full()
                .gap(5.)
                .center_y()
                .child(models)
                .child(effort)
                .child(
                    row()
                        .w(164.)
                        .child(flex())
                        .child(recorder(m, t, preset.title(), key, 123.)),
                )
                .child(actions),
        );
    }
    body.child(section(t, title)).child(group)
}

#[cfg(test)]
mod tests {
    use super::*;
    use rune::{Mods, PhysicalInput, PhysicalKeyCode as Code};

    fn press(rt: &mut rune::Runtime<State>, key: Code, mods: Mods) {
        for pressed in [true, false] {
            rt.physical_input(PhysicalInput::Key {
                key,
                mods,
                pressed,
                repeat: false,
                text: None,
                consumed_mods: Default::default(),
            });
            rt.frame(0.);
        }
    }

    #[test]
    fn compact_shortcut_records_rejects_clears_and_restores() {
        let mut rt = app().headless_runtime((760., 480.), rune::Env::new(true, 1.));
        rt.update(|s, tx| {
            preview::dashboard(s);
            s.act(Action::Preferences(Section::Shortcuts), tx);
        });
        rt.frame(0.);
        let name = "New Project…";
        let key = "shortcut-New Project…";
        let cmd = Mods {
            cmd: true,
            ..Default::default()
        };
        rt.click(key);
        press(&mut rt, Code::KeyS, cmd);
        assert!(
            rt.state.model.settings.recorders[name]
                .rejection()
                .is_some()
        );
        assert!(!rt.state.model.prefs.shortcuts.contains_key(name));
        press(&mut rt, Code::KeyG, Mods { shift: true, ..cmd });
        assert!(rt.state.model.prefs.shortcuts.contains_key(name));
        rt.click(key);
        press(&mut rt, Code::Backspace, Mods::default());
        assert_eq!(rt.state.model.prefs.shortcuts[name], "");
        rt.click("restore-New Project…");
        rt.frame(0.);
        assert!(!rt.state.model.prefs.shortcuts.contains_key(name));
        assert!(!rt.state.model.settings.recorders.contains_key(name));
        assert_eq!(rt.state.model.settings.section, Section::Shortcuts);
    }
}
