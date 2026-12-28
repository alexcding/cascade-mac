use super::*;
use session::prompt::Prompt;

pub(super) fn card(p: &Prompt, t: Theme, busy: bool) -> El {
    render(p, t, busy, None)
}
pub(super) fn chat_card(request: &chat_request::Request, t: Theme, busy: bool, pane: bool) -> El {
    render(
        &request.form,
        t,
        busy || request.submitted,
        Some((pane, &request.key)),
    )
}
fn render(p: &Prompt, t: Theme, busy: bool, chat: Option<(bool, &chat_request::Key)>) -> El {
    let scope = match chat {
        None => "agent",
        Some((true, _)) => "pane",
        Some((false, _)) => "thread",
    };
    let r = &p.request;
    let id = &p.id;
    let mut content = scroll(&format!("{scope}-request"))
        .w_full()
        .min_h(if r["prompt"]["kind"] == "question" {
            152.
        } else {
            95.
        })
        .max_h(190.)
        .gap(7.);
    let mut buttons = row().w_full().center_y().gap(6.);
    if chat.is_none() {
        buttons = buttons.child(t.button(tr("Terminal"), Terminal(true)))
    }
    buttons = buttons.child(flex());
    let button = |name: &str, choice: &'static str, primary| {
        t.push_button(
            name,
            match chat {
                Some((side, k)) => ChatReply(side, k.clone(), chat_request::Reply::Submit(choice)),
                None => Permission(id.clone(), choice),
            },
            primary,
            busy || !p.permits(choice),
        )
        .key(format!("{scope}-{choice}"))
    };
    if p.permits("deny") {
        buttons = buttons.child(button(tr("Decline"), "deny", false))
    }
    if r["prompt"]["kind"] == "question" {
        for (i, q) in p.questions().iter().enumerate() {
            content = content.child(
                label(field(q, "question"), 13., 590., t.ink)
                    .w_full()
                    .wrap_anywhere()
                    .key(if chat.is_none() {
                        format!("question-{i}")
                    } else {
                        format!("{scope}-question-{i}")
                    }),
            );
            for (j, item) in list(&q["options"]).iter().enumerate() {
                let name = field(item, "label");
                let selected = p.selected[i].iter().any(|v| v == name)
                    && (q["multiSelect"] == true || p.other[i].text.trim().is_empty());
                let mut choice = col()
                    .w_full()
                    .gap(3.)
                    .padding(7.)
                    .radius(shape::FIELD)
                    .fill(if selected { t.selected } else { t.control })
                    .hover(t.hover)
                    .child(
                        label(name, 13., 500., if selected { t.accent } else { t.ink })
                            .w_full()
                            .wrap_anywhere(),
                    );
                let desc = field(item, "description");
                if !desc.is_empty() {
                    choice = choice.child(label(desc, 12., 420., t.muted).w_full().wrap_anywhere())
                }
                content = content.child(click(
                    choice.key(if chat.is_none() {
                        format!("option-{i}-{j}")
                    } else {
                        format!("{scope}-option-{i}-{j}")
                    }),
                    name,
                    match chat {
                        Some((side, k)) => {
                            ChatReply(side, k.clone(), chat_request::Reply::Pick(i, j))
                        }
                        None => AnswerOption(id.clone(), i, j),
                    },
                ))
            }
            let side = chat.map(|(side, _)| side);
            content = content.child(
                text_input(&p.other[i], TextStyle::new(13., 420.))
                    .w_full()
                    .h(30.)
                    .single_line()
                    .padding(6.)
                    .radius(shape::FIELD)
                    .border(0.7, t.rule)
                    .focus_border(t.accent)
                    .color(t.ink)
                    .label(tr("Other answer"))
                    .placeholder(tr("Write an answer"), t.muted)
                    .key(format!("{scope}-other-{id}-{i}"))
                    .on_edit(move |s: &mut State| {
                        let form = match side {
                            None => s.model.agent_prompt.as_mut().unwrap(),
                            Some(true) => &mut s.pane.approval.as_mut().unwrap().form,
                            Some(false) => &mut s.model.work.approval.as_mut().unwrap().form,
                        };
                        &mut form.other[i]
                    }),
            );
        }
        buttons = buttons.child(button(tr("Submit"), "answer", true))
    } else {
        content = content.child(
            label(trf("Allow %@?", &[&field(r, "tool")]), 14., 600., t.ink)
                .w_full()
                .wrap_anywhere(),
        );
        for key in ["reason", "detail", "old", "new"] {
            if let Some(value) = r[key].as_str().filter(|v| !v.is_empty()) {
                let text = match key {
                    "old" => format!("Before\n{value}"),
                    "new" => format!("After\n{value}"),
                    _ => value.into(),
                };
                content = content.child(label(text, 12.5, 430., t.ink).w_full().wrap_anywhere())
            }
        }
        if r["truncated"] != false {
            content = content.child(
                label(
                    if chat.is_some() {
                        tr("Incomplete request. Approval is unavailable.")
                    } else {
                        tr("Open Terminal to review the full request.")
                    },
                    12.,
                    480.,
                    t.warn,
                )
                .w_full()
                .wrap(),
            )
        }
        if p.permits("allow-lasting") {
            if let Some(choice) = list(&r["prompt"]["choices"])
                .iter()
                .find(|c| c["sessionOnly"] == true)
            {
                content = content.child(
                    label(field(choice, "detail"), 12., 430., t.muted)
                        .w_full()
                        .wrap_anywhere(),
                )
            }
            content = content.child(button(tr("Allow for Session"), "allow-lasting", false))
        }
        if p.permits("allow") {
            buttons = buttons.child(button(tr("Allow Once"), "allow", true))
        }
    }
    col()
        .w_full()
        .key(format!("{scope}-request-{id}"))
        .padding(14.)
        .gap(10.)
        .child(content)
        .child(buttons)
}

pub(super) fn choices(
    menu: &std::sync::Arc<session::choices::Menu>,
    edit: &TextEdit,
    t: Theme,
    busy: bool,
) -> El {
    let mut panel = col()
        .key("cli-menu")
        .w_full()
        .padding(14.)
        .gap(8.)
        .child(label(&menu.title, 13., 590., t.ink).truncate().w_full());
    let mut buttons = row()
        .w_full()
        .gap(8.)
        .child(t.button(tr("Terminal"), Terminal(true)))
        .child(flex());
    if let Some(hint) = &menu.input {
        let chosen = menu.clone();
        let action = if menu.prompt { tr("Submit") } else { tr("Search") };
        panel = panel.child(
            row()
                .w_full()
                .gap(6.)
                .center_y()
                .child(
                    text_input(edit, TextStyle::new(13., 430.))
                        .key("cli-edit")
                        .label(action)
                        .single_line()
                        .autofocus()
                        .h(30.)
                        .pt(7.)
                        .px(8.)
                        .grow(1.)
                        .min_w(0.)
                        .radius(7.)
                        .fill(t.control)
                        .color(t.ink)
                        .placeholder(hint, t.muted)
                        .read_only(busy)
                        .on_edit(|s: &mut State| &mut s.choices.edit)
                        .on_submit(move |s: &mut State, tx| s.act(CliEdit(chosen.clone()), tx)),
                )
                .child(t.push_button(
                    action,
                    CliEdit(menu.clone()),
                    true,
                    busy || if menu.prompt {
                        edit.text.trim().is_empty()
                    } else {
                        edit.text.trim() == menu.written
                    },
                )),
        );
        if !menu.prompt && menu.items.is_empty() {
            panel = panel.child(label(tr("No matches"), 12., 430., t.muted));
        }
    }
    if !menu.items.is_empty() {
        let height = (menu.items.len() as f32 * 32.).min(155.);
        let mut items = scroll("cli-choices")
            .w_full()
            .min_h(height)
            .max_h(height)
            .gap(2.);
        for (i, item) in menu.items.iter().enumerate() {
            let choice = row()
                .key(format!("cli-choice-{i}"))
                .w_full()
                .min_h(30.)
                .px(10.)
                .center_y()
                .radius(8.)
                .hover(t.hover)
                .disabled(busy || (menu.input.is_some() && edit.text.trim() != menu.written))
                .child(
                    label(item, 13., 460., t.ink)
                        .min_w(0.)
                        .truncate()
                        .grow(1.)
                        .help(item),
                );
            let choice = if menu.marked == i {
                choice.fill(t.selected)
            } else {
                choice
            };
            items = items.child(click(choice, item, CliChoice(menu.clone(), Some(i))))
        }
        panel = panel.child(items);
        if menu.more {
            panel = panel.child(label(
                tr("Open Terminal for the full list."),
                12.,
                410.,
                t.muted,
            ))
        }
    }
    if !menu.items.is_empty() || menu.input.is_some() {
        buttons = buttons.child(
            t.button(tr("Back"), CliChoice(menu.clone(), None))
                .disabled(busy),
        );
    }
    panel.child(buttons)
}
