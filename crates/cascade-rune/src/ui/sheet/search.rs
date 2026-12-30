use super::*;
use chrono::{Datelike, Local, NaiveDate};
fn group(today: NaiveDate, date: NaiveDate) -> &'static str {
    let days = (today - date).num_days();
    let weekday = today.weekday().num_days_from_monday() as i64;
    let months = (today.year() - date.year()) * 12 + today.month() as i32 - date.month() as i32;
    if days <= 0 {
        tr("Today")
    } else if days == 1 {
        tr("Yesterday")
    } else if days <= weekday {
        tr("This Week")
    } else if days <= weekday + 7 {
        tr("Last Week")
    } else if months == 0 {
        tr("This Month")
    } else if months == 1 {
        tr("Last Month")
    } else {
        tr("Older")
    }
}

pub(super) fn view(m: &Model, t: Theme, width: f32, height: f32) -> El {
    let f = &m.form;
    let q = f.name.text.trim().to_lowercase();
    let mut items = Vec::new();
    let mut add = |page: Page, title: String, id: &str, branch: &str, date: &str| {
        let project = m
            .library
            .projects
            .iter()
            .find(|p| p.info.id == id)
            .map(|p| p.info.name.as_str())
            .unwrap_or_default();
        let haystack = format!("{title} {project} {branch}").to_lowercase();
        let hit = f.hits.get(&page);
        let titled = q.split_whitespace().all(|w| haystack.contains(w));
        if titled || hit.is_some() {
            let lower = title.to_lowercase();
            let rank = if !titled {
                4 + hit.unwrap().0
            } else if lower.starts_with(&q) {
                0
            } else if lower.split_whitespace().any(|w| w.starts_with(&q)) {
                1
            } else if lower.contains(&q) {
                2
            } else {
                3
            };
            let time = date
                .parse::<chrono::DateTime<chrono::FixedOffset>>()
                .ok()
                .map(|d| d.with_timezone(&Local));
            items.push((
                rank,
                std::cmp::Reverse(time),
                page,
                title,
                project.to_owned(),
            ));
        }
    };
    if f.scope != 2 {
        for task in &m.library.tasks {
            add(
                Page::Task(task.id.clone()),
                task.label(),
                &task.project_id,
                &task.branch,
                &task.created_at,
            )
        }
    }
    if f.scope != 1 {
        for c in m.library.visible_chats() {
            add(
                Page::Chat(field(c, "id").into()),
                chat_title(c),
                field(c, "projectId"),
                "",
                field(c, "updatedAt"),
            )
        }
    }
    items.sort_by_key(|x| (x.0, x.1));
    // Mochis' Jump To: a white dialog over the dimmed window, quiet headings, round rows.
    let quiet = !t.classic;
    let faint = Color::srgb(if t.dark { 0x858585 } else { 0x808080 });
    let mut chips = if quiet {
        row().w_full().gap(4.).px(16.).pb(4.)
    } else {
        row().w_full().gap(4.).px(8.).pt(8.).pb(2.)
    };
    for (i, title) in [tr("All"), tr("Sessions"), tr("Chats")].into_iter().enumerate() {
        chips = chips.child(
            click(
                row()
                    .px(if quiet { 12. } else { 8. })
                    .h(if quiet { 28. } else { 24. })
                    .radius(if quiet { 14. } else { shape::capsule(24.) })
                    .center()
                    .hover(t.hover)
                    .fill(if f.scope == i {
                        t.selected
                    } else {
                        t.ink.alpha(0.)
                    })
                    .child(label(
                        title,
                        13.,
                        510.,
                        if f.scope == i { t.ink } else { t.muted },
                    )),
                title,
                Action::Scope(i),
            )
            .key(format!("scope-{i}"))
            .a11y_selected(f.scope == i),
        )
    }
    let mut list = if quiet {
        col().w_full().px(8.).pb(8.).gap(2.)
    } else {
        col().w_full().padding(8.)
    };
    let index = f
        .highlighted
        .as_ref()
        .and_then(|wanted| items.iter().position(|item| &item.2 == wanted))
        .unwrap_or(0);
    let mut pages = Vec::new();
    let mut last = "";
    let mut h = if quiet { 8f32 } else { 16f32 };
    let today = Local::now().date_naive();
    for (i, (rank, date, page, title, project)) in items.into_iter().enumerate() {
        let day = date
            .0
            .map(|d| group(today, d.date_naive()))
            .unwrap_or(tr("Older"));
        if q.is_empty() && day != last {
            last = day;
            h += if quiet { 30. } else { 26. };
            list = list.child(if quiet {
                row()
                    .h(28.)
                    .px(8.)
                    .pt(4.)
                    .center_y()
                    .child(label(day, 12., 450., faint))
            } else {
                row()
                    .h(26.)
                    .center_y()
                    .px(8.)
                    .child(label(day, 12., 550., t.muted))
            })
        }
        let icon = if matches!(page, Page::Chat(_)) {
            "bubble-text"
        } else {
            "tool-terminal"
        };
        let snippet = f.hits.get(&page).map(|(_, text)| text);
        let line_h = match (quiet, snippet.is_some()) {
            (true, true) => 50.,
            (true, false) => 48.,
            (false, true) => 52.,
            (false, false) => 36.,
        };
        let mut name = col()
            .min_w(0.)
            .grow(1.)
            .gap(3.)
            .child(label(&title, 13., 460., t.ink).w_full().truncate());
        if let Some(text) = snippet {
            name = name.child(
                label(text, 12., 400., t.muted)
                    .w_full()
                    .truncate()
                    .help_when_truncated(text),
            )
        }
        let identity = page.clone();
        let action = if rank >= 4 {
            Action::OpenConversation(page)
        } else {
            Action::Select(page)
        };
        pages.push((identity.clone(), action.clone()));
        list = list.child(
            click(
                if quiet {
                    row()
                        .w_full()
                        .h(line_h)
                        .radius(12.)
                        .center_y()
                        .gap(10.)
                        .px(8.)
                        .hover(t.hover)
                        .fill(if index == i {
                            t.ink.alpha(0.08)
                        } else {
                            t.ink.alpha(0.)
                        })
                        .child(row().size(30., 30.).center().child(glyph(icon, 17., t.muted)))
                        .child(name)
                        .child(label(project, 13., 400., faint).max_w(150.).truncate())
                } else {
                    row()
                        .w_full()
                        .h(line_h)
                        .radius(shape::CARD)
                        .continuous_corners()
                        .center_y()
                        .gap(8.)
                        .px(8.)
                        .fill(if index == i {
                            t.selected
                        } else {
                            t.ink.alpha(0.)
                        })
                        .child(glyph(icon, 18., t.muted))
                        .child(name)
                        .child(label(project, 12., 430., t.muted).max_w(150.).truncate())
                },
                &title,
                action,
            )
            .key(format!("search-{i}"))
            .on_hover_change(move |s: &mut State, over, tx| {
                if over {
                    s.act(Action::Highlight(identity.clone()), tx)
                }
            }),
        );
        h += line_h + if quiet { 2. } else { 0. };
    }
    if !m.error.is_empty() {
        h += 34.;
        list = list.child(
            label(tr(&m.error), 12., 430., t.danger)
                .w_full()
                .h(34.)
                .truncate()
                .help_when_truncated(&m.error),
        )
    } else if pages.is_empty() {
        h = 52.;
        list = list.child(row().h(36.).px(8.).center_y().child(label(
            if f.search_due.is_some() || m.requests.pending.contains_key(&Read::Search) {
                tr("Searching conversations…")
            } else if q.is_empty() {
                tr("No sessions or chats yet")
            } else {
                tr("No results")
            },
            13.,
            430.,
            t.muted,
        )))
    }
    let h = if quiet {
        h.min(460.).min(height - 180.)
    } else {
        h.min(380.).min(height - 143.)
    };
    let field = text_input(&f.name, TextStyle::new(if quiet { 14. } else { 15. }, 400.))
        .single_line()
        .autofocus()
        .key("thread-search-field")
        .label(tr("Search Threads"))
        .placeholder(tr("Search sessions and chats…"), t.muted)
        .w_full()
        .px(if quiet { 0. } else { 16. })
        .h(if quiet { 20. } else { 40. })
        .pt(if quiet { 0. } else { 10. })
        .color(t.ink)
        .on_edit(|s: &mut State| &mut s.model.form.name)
        .on_input_change(|s: &mut State, tx| {
            s.act(Action::QueryChanged, tx);
            tx.scroll_into_view("search-0")
        });
    let card = if quiet {
        // Centered by the dimmed layer it stands on.
        panel(t, Sheet::Search, tr("Search Threads"), 560., true)
            .fill(t.raised)
            .child(
                row()
                    .w_full()
                    .h(52.)
                    .px(20.)
                    .gap(8.)
                    .center_y()
                    .child(glyph("magnifying-glass", 18., t.muted))
                    .child(field.grow(1.).min_w(0.)),
            )
    } else {
        panel(t, Sheet::Search, tr("Search Threads"), 500., true)
            .absolute((width - 500.) / 2., (height - h - 87.).clamp(56., 104.))
            .child(field)
            .child(rule(t))
    };
    card.child(chips)
        .child(scroll("results").min_h(h).max_h(h).child(list))
        .on_key_preview(move |s: &mut State, k, tx| {
            match k.key {
                Key::Tab => {
                    s.act(
                        Action::Scope((s.model.form.scope + if k.mods.shift { 2 } else { 1 }) % 3),
                        tx,
                    );
                    tx.scroll_into_view("search-0")
                }
                Key::Enter => {
                    if let Some((_, page)) = pages.get(index) {
                        s.act(page.clone(), tx)
                    }
                }
                Key::Down | Key::Up if !pages.is_empty() => {
                    let next = if k.key == Key::Up {
                        index.saturating_sub(1)
                    } else {
                        (index + 1).min(pages.len() - 1)
                    };
                    s.act(Action::Highlight(pages[next].0.clone()), tx);
                    tx.scroll_into_view(format!("search-{next}"));
                }
                _ => return false,
            }
            true
        })
}
