use super::*;
use crate::{State, clock, icons::ICONS, item::sheen};
use base64::Engine as _;
use rune::{Icon, Span, Tx, icon, row};
use rune_kit::{Markdown, MarkdownStyle, syntax::Syntax};
use std::{
    collections::HashMap,
    sync::OnceLock,
    time::{SystemTime, UNIX_EPOCH},
};

#[derive(Clone, Copy)]
pub(super) struct Ink {
    pub fg: Color,
    pub muted: Color,
    pub border: Color,
    pub dim: Color,
    bubble: Color,
    chip: Color,
    block: Color,
    code: Color,
    red: Color,
    green: Color,
}
fn asset(name: &str) -> Option<&'static Icon> {
    static ALL: OnceLock<HashMap<&str, Icon>> = OnceLock::new();
    let all = ALL.get_or_init(|| {
        ICONS
            .iter()
            .filter_map(|&(name, b)| Some((name, Icon::svg(name, std::str::from_utf8(b).ok()?))))
            .collect()
    });
    all.get(name)
}
pub(crate) fn glyph(name: &str, size: f32, color: Color) -> El {
    asset(name).map_or_else(el, |svg| icon(svg, size).color(color))
}
fn button(name: &str, size: f32, width: f32, color: Color) -> El {
    row()
        .size(width, width)
        .center()
        .radius(width / 2.)
        .hover(color.alpha(0.08))
        .child(glyph(name, size, color))
}
fn copy(value: &str, code: bool, u: f32, ink: Ink, id: String, done: bool) -> El {
    let value = value.to_owned();
    button(
        if done {
            "check"
        } else if code {
            "md-copy"
        } else {
            "reply-copy"
        },
        18. * u,
        if code { 36. } else { 29.8 } * u,
        ink.muted,
    )
    .on_press(move |s: &mut Chat, _: &mut Tx| {
        (s.tell)(4, &value);
        s.copied = Some((id.clone(), std::time::Instant::now()));
        s.invalidate();
    })
}
// The final cell has a full column gap after it. The table ends in the
// copy action, without an extra line below the last row.
fn finish_table(table: &mut El, u: f32) {
    table.expand_memo();
    for child in &mut table.children {
        match child.role_name() {
            "row" => {
                child.expand_memo();
                if let Some(cell) = child.children.last_mut()
                    && matches!(cell.role_name(), "cell" | "columnheader")
                {
                    cell.set_pr(24. * u);
                }
            }
            _ if child.key_ref() == Some("s-end") => {
                child.set_h(0.);
            }
            _ if child.key_ref().is_some_and(|key| {
                key.strip_prefix('s')
                    .is_some_and(|index| index.parse::<usize>().is_ok())
            }) =>
            {
                child.set_h(1.);
            }
            _ if child.text.is_none() => finish_table(child, u),
            _ => {}
        }
    }
}

fn press(line: El, key: &Option<String>) -> El {
    let Some(key) = key.clone() else { return line };
    line.on_press(move |s: &mut Chat, _: &mut Tx| (s.tell)(0, &key))
}
fn counts(added: u32, removed: u32, p: Ink, font: TextStyle) -> Option<El> {
    (added > 0 || removed > 0).then(|| {
        row()
            .gap(4.)
            .child(text(format!("+{added}")).font(font).color(p.green))
            .child(text(format!("-{removed}")).font(font).color(p.red))
    })
}
impl Chat {
    pub(super) fn ink(&self) -> Ink {
        let c = |d, l| Color::srgb(if self.dark { d } else { l });
        let muted = c(0xedf4ff, 0x090d14);
        // Diff rows composite against opaque RGB. Resolve the translucent
        // code surface once in sRGB so the rows and card share the same
        // background on both the Mac's charcoal and the phone's black.
        let [_, r, g, b] = self.surface.to_be_bytes();
        let channel = |n: u8| {
            let n = f32::from(n);
            (if self.dark { 0.9 * n + 25.5 } else { 0.95 * n }).round() as u8
        };
        Ink {
            fg: c(0xededed, 0x0d0d0d),
            muted: muted.alpha(0.65),
            dim: muted.alpha(0.52),
            border: c(0xfcfcfc, 0x0d0d0d).alpha(if self.dark { 0.072 } else { 0.069 }),
            bubble: c(0x333333, 0xe9e9e9).alpha(if self.dark { 0.85 } else { 0.5 }),
            chip: c(0xf7f7f7, 0x0b0b0b).alpha(if self.dark { 0.122 } else { 0.09 }),
            code: c(0xfcfcfc, 0x0d0d0d).alpha(if self.dark { 0.026 } else { 0.03 }),
            block: Color::srgb_u8(channel(r), channel(g), channel(b)),
            red: Color::srgb(0xe02e2a),
            green: Color::srgb(0x00a240),
        }
    }
    fn markdown(&self, i: usize, muted: bool) -> El {
        let item = &self.items[i];
        let p = self.ink();
        let m = self.metrics;
        let u = m.unit;
        let fg = if muted {
            p.muted
        } else if item.is_user() && self.dark {
            Color::WHITE
        } else {
            p.fg
        };
        let color = |dark, light| Color::srgb(if self.dark { dark } else { light });
        // Rune resolves this to San Francisco on both macOS and iOS.
        let font =
            |size, weight| TextStyle::new(size, weight).family(rune::Family::Named("System Font"));
        let dark = self.dark;
        let rule = if dark {
            Color::WHITE.alpha(0.2)
        } else {
            Color::BLACK.alpha(0.15)
        };
        let check = Color::WHITE.alpha(if dark { 0.19 } else { 1. });
        let style = MarkdownStyle::neutral(self.dark)
            .text(fg)
            .muted(p.muted)
            .link(fg)
            .text_width((self.size.0 - self.side() * 2.).max(m.body))
            .image_margin(16. * u, 24. * u)
            .body_font(font(m.body, 400.).lh(m.line()))
            .strong_weight(600.)
            .code_block_font(
                TextStyle::new(m.code, 400.)
                    .family(rune::Family::SystemMono)
                    .lh(20. * u),
            )
            .syntax(Syntax::Keyword, color(0xf8a6c8, 0xab4f7a))
            .syntax(Syntax::String, color(0x83d197, 0x3a843f))
            .syntax(Syntax::Number, color(0xf1a275, 0xac4f23))
            .syntax(Syntax::Comment, color(0xb9b9b9, 0x4f4f4f))
            .syntax(Syntax::Function, color(0xb897f4, 0x643cae))
            .syntax(Syntax::Type, color(0xb897f4, 0x643cae))
            .syntax(Syntax::Punctuation, fg)
            .code_block_text(fg)
            .plain_code_text(fg)
            .diagram(
                color(0x252338, 0xececfe),
                color(0xb897f4, 0x9875ff),
                color(0xcccccc, 0x333333),
            )
            .diagram_surface(Color::BLACK.alpha(0.), Color::BLACK.alpha(0.), p.chip)
            .diagram_font(font(m.body, 400.))
            .inline_code_font(0.92, 400.)
            .quote(rule, 4. * u, 20. * u, fg)
            .heading_font(1, font(24. * u, 600.).lh(32. * u))
            .heading_font(2, font(20. * u, 600.).lh(28. * u))
            .heading_font(3, font(18. * u, 600.).lh(28. * u))
            .heading_font(4, font(m.body, 600.).lh(24. * u))
            .heading_font(5, font(m.body, 600.).lh(m.line()))
            .heading_font(6, font(m.body, 600.).lh(m.line()))
            .heading_color(fg)
            .heading_margin(1, 16. * u, 8. * u)
            .heading_margin(2, 16. * u, 4. * u)
            .heading_margin(3, 16. * u, 4. * u)
            .heading_margin(4, 16. * u, 0.)
            .heading_margin(5, 0., 0.)
            .heading_margin(6, 0., 0.)
            .inline_code_bg(p.chip)
            .inline_code_pad(6. * u)
            // Rune uses the RGB channels of the code surface when compositing
            // inserted and deleted lines, even when the card draws the fill.
            .code_block(p.block.alpha(0.), Color::TRANSPARENT)
            .diff(Color::BLACK.alpha(0.), Color::BLACK.alpha(0.))
            .diff_text(color(0x83d197, 0x3a843f), p.red)
            .diff_hunk(color(0xf5b44a, 0xd97706))
            .code_block_radius(0.)
            .code_block_padding(20. * u, 0.)
            .table_full_width(true)
            .table_flush_left(true)
            .table_outline(None)
            .table_shrink(rune_kit::TableShrink::WidestFirst)
            .table_tabular_figures(true)
            .table_column_rules(None)
            .table_radius(0.)
            .table_header_fill(Color::BLACK.alpha(0.))
            .table_header_rule(rule)
            .table_rules(rule.alpha(0.05))
            .table_font(font(14. * u, 400.).lh(26. * u))
            .table_header_weight(600.)
            .table_header_text(fg)
            // The one-point dividers take half a point more than Rune's hairlines.
            .table_cell_padding(10. * u, (10. * u - 0.25).max(0.))
            .table_header_pad(10. * u, 3. * u)
            .table_margin(16. * u, 8. * u)
            .code_margin(20. * u, 20. * u)
            .paragraph_margin(4. * u, 4. * u)
            .rule_margin(28. * u, 28. * u)
            .rule(rule)
            .quote_margin(4. * u, 8. * u)
            .list_nested_indent(32. * u, 37. * u)
            .list_item_line_height(m.line())
            .list(32. * u, 0.)
            .task_checkbox(16. * u, 2. * u, 0., None, check, fg, check, rule)
            .list_margin(0., 8. * u)
            .selection(Color::srgb(0x007aff).alpha(0.25));
        let key = self.keys[i].clone();
        let copied = self.copied.as_ref().map(|(k, _)| k.clone());
        let wrapped: Vec<_> = self
            .wrapped
            .iter()
            .filter(|(k, _)| k == &key)
            .map(|(_, n)| *n)
            .collect();
        let images = self.images.clone();
        let folder = (!self.folder.is_empty()).then(|| self.folder.clone());
        let preview_folder = folder.clone();
        let raw = item.markdown().unwrap_or_default();
        let prepared = if item.is_user() {
            None
        } else {
            crate::markup::prepare(raw, folder.as_deref())
        };
        let pictures = Rc::new(std::cell::RefCell::new(Vec::new()));
        let handles = pictures.clone();
        let failures = Rc::new(std::cell::RefCell::new(Vec::new()));
        let failed_files = failures.clone();
        let frame = move |card, name: &str, lang: String, wrap: Option<El>, copy| {
            let head = row()
                .w_full()
                .items_center()
                .pl(20. * u)
                .pr(6. * u)
                .h(48. * u)
                .child(glyph(name, 18. * u, p.fg))
                .child(
                    text(lang)
                        .truncate()
                        .font(font(14. * u, 500.))
                        .color(p.fg)
                        .pl(8. * u)
                        .grow(1.),
                )
                .children(wrap)
                .child(copy);
            col()
                .w_full()
                .fill(p.block)
                .border(1., rule.alpha(0.05))
                .border_layout()
                // The header owns the space above the first code line.
                .pb(12. * u)
                .radius(24. * u)
                .child(head)
                .child(card)
        };
        let diff_key = key.clone();
        let diff_copy = copied.clone();
        let diagram_key = key.clone();
        let diagram_copy = copied.clone();
        let source = prepared.as_deref().unwrap_or(raw);
        // Use the same table plan as Rune's windowed body. Mixed documents
        // keep their per-block styling and individual copy sources.
        let windowed = m.touch && !item.live()
            && source.trim_start().lines().next().is_some_and(|header| header.contains('|'))
            && Markdown::new(source).scroll_wide(true).table_plan(0, &style)
                .is_some_and(|plan| plan.source().trim() == source.trim());
        let md = Markdown::new(source)
            .key(format!("{}-md", self.keys[i]))
            .images(move |url| {
                let image = if let Some(data) = url.strip_prefix("data:image/") {
                    let (mime, encoded) = data.split_once(";base64,")?;
                    let bytes = base64::engine::general_purpose::STANDARD
                        .decode(encoded)
                        .ok()?;
                    images.load_mime(bytes, &format!("image/{mime}"), 768., 2.)
                } else {
                    let file = images.file(crate::markup::picture(url, folder.as_deref())?, 768., 2.);
                    if file.error().is_some() {
                        failed_files.borrow_mut().push(file.id());
                    }
                    file
                };
                handles.borrow_mut().push(image.clone());
                Some(image)
            })
            .image_frame(move |image, frame| {
                if m.touch {
                    return image;
                }
                let source = if frame.src.starts_with("data:image/") {
                    frame.src.to_owned()
                } else if let Some(path) = crate::markup::picture(frame.src, preview_folder.as_deref()) {
                    path.to_string_lossy().into_owned()
                } else {
                    return image;
                };
                image.on_press(move |s: &mut Chat, _: &mut Tx| (s.tell)(12, &source))
            })
            .selectable(true)
            .hard_breaks(item.is_user())
            .link_pill(move |url| {
                let name = url
                    .strip_prefix("file://")
                    .or_else(|| url.starts_with('/').then_some(url))?;
                let path = name
                    .split('#')
                    .next()?
                    .trim_end_matches(|c: char| c.is_ascii_digit() || c == ':');
                let icon = asset(crate::markup::file_icon(path))?;
                Some((
                    rune::PillStyle::new()
                        .icon(icon)
                        .fg(p.fg)
                        .bg(Color::BLACK.alpha(0.))
                        .pad_x(1. * u)
                        .margin_x(0.),
                    None,
                ))
            })
            .scroll_wide(true)
            .windowed(windowed)
            .wrap_anywhere(true)
            .tasks_read_only()
            .streaming(item.live())
            .on_link(|s: &mut Chat, url| (s.tell)(1, url))
            .quote_frame(move |mut quote, frame| {
                if let [bar, body] = quote.children.as_mut_slice() {
                    bar.set_radius(2. * u);
                    body.expand_memo();
                    for block in &mut body.children {
                        block.style.set_margin_top(0.);
                    }
                    if let Some((symbol, title)) =
                        frame.text.lines().next().and_then(crate::markup::alert)
                        && let Some(first) = body.children.first_mut()
                    {
                        let accent = match title {
                            "Tip" => p.green,
                            "Caution" => p.red,
                            "Warning" => Color::srgb(if dark { 0xf5b44a } else { 0xd97706 }),
                            "Important" => Color::srgb(if dark { 0x918dff } else { 0x615fff }),
                            _ => Color::srgb(if dark { 0xf2612d } else { 0xc74614 }),
                        };
                        bar.set_fill(accent);
                        *first = row()
                            .items_center()
                            .gap(8. * u)
                            .h(m.line())
                            .child(glyph(symbol, m.body * 1.1, accent))
                            .child(text(title).font(font(m.body, 600.)).color(accent));
                    }
                }
                col().w_full().py(8. * u).child(quote)
            })
            .code_wrap(move |index, _| wrapped.contains(&index))
            .diff_frame(move |card, diff| {
                let id = format!("{diff_key}-diff-{}", diff.index);
                let done = diff_copy.as_ref() == Some(&id);
                frame(
                    card,
                    "code-brackets",
                    "Diff".into(),
                    None,
                    copy(diff.source, true, u, p, id, done),
                )
            })
            .diagram_frame(move |card, diagram| {
                let id = format!("{diagram_key}-{}", diagram.index);
                let done = diagram_copy.as_ref() == Some(&id);
                frame(
                    card,
                    "code-brackets",
                    "Mermaid".into(),
                    None,
                    copy(diagram.source, true, u, p, id, done),
                )
            })
            .code_frame(move |card, c| {
                let k = (key.clone(), c.index);
                let copy_id = format!("{key}-{}", c.index);
                let done = copied.as_ref() == Some(&copy_id);
                let wrap = button(
                    "md-wrap",
                    18. * u,
                    36. * u,
                    if c.wrapped { p.fg } else { p.muted },
                )
                .on_press(move |s: &mut Chat, _: &mut Tx| {
                    if !s.wrapped.remove(&k) {
                        s.wrapped.insert(k.clone());
                    }
                    s.invalidate();
                });
                let info = crate::markup::fence(c.language.unwrap_or_default());
                let (name, lang) = if let Some((file, dir, lines)) = info.file {
                    let glyph = crate::markup::file_icon(&file);
                    let location = [Some(file), (!dir.is_empty()).then_some(dir), lines]
                        .into_iter()
                        .flatten()
                        .collect::<Vec<_>>()
                        .join("  ");
                    (glyph, location)
                } else {
                    (
                        "code-brackets",
                        crate::markup::language_name(&info.language),
                    )
                };
                frame(
                    card,
                    name,
                    lang,
                    Some(wrap),
                    copy(c.source, true, u, p, copy_id, done),
                )
            });
        let md = if item.live() { md.reveal(0.18) } else { md };
        let mut body = crate::markup::render(md, &style, fg, Some(u)).selection_group(m.touch);
        // Rune collapses a paragraph's margin into its parent. The transcript
        // uses a full paragraph gap only between adjacent paragraphs.
        let mut previous = "";
        let mut tables = 0;
        for block in &mut body.children {
            let role = block.role_name();
            if role == "text" && previous == "text" {
                block
                    .style
                    .set_margin_top(if item.is_user() { m.line() } else { 16. * u });
            } else if role == "separator" {
                block.set_h(1.);
            } else if role == "table" {
                finish_table(block, u);
                tables += 1;
            }
            previous = role;
        }
        if tables != 0 && !item.live() {
            let sources = if windowed { vec![source.trim()] } else { crate::markup::tables(source) };
            if sources.len() == tables {
                let mut sources = sources.into_iter().enumerate();
                for table in body
                    .children
                    .iter_mut()
                    .filter(|b| b.role_name() == "table")
                {
                    let Some((n, source)) = sources.next() else {
                        break;
                    };
                    let id = format!("{}-table-{n}", self.keys[i]);
                    let done = self.copied.as_ref().is_some_and(|(key, _)| key == &id);
                    let action = copy(source, true, u, p, id, done)
                        .size(24. * u, 24. * u)
                        .scale(0.75);
                    let action = if m.touch {
                        action
                    } else {
                        action.group_opacity(0., 1.)
                    };
                    let content = std::mem::replace(table, el());
                    *table = col().w_full().hover_group().child(content).child(
                        row()
                            .w_full()
                            .h(14. * u)
                            .justify_end()
                            .items_center()
                            .child(action.offset(0., -5. * u)),
                    );
                }
            }
        }
        if !failures.borrow().is_empty() {
            let failed = failures.take();
            body = body.child(row().child(
                text("Retry image load")
                    .role("button")
                    .font(font(m.body, 500.))
                    .color(color(0x409cff, 0x007aff))
                    .on_press(move |s: &mut Chat, _: &mut Tx| {
                        for id in &failed {
                            s.images.evict(*id);
                        }
                        s.invalidate();
                    }),
            ));
        }
        if !pictures.borrow().is_empty() {
            self.pictures
                .borrow_mut()
                .insert(self.keys[i].clone(), pictures.take());
        }
        body
    }
    pub(super) fn body(&self, i: usize) -> El {
        let item = &self.items[i];
        let m = self.metrics;
        let u = m.unit;
        let p = self.ink();
        let tight = (m.body * 1.45).round();
        let font = TextStyle::new(m.body, 400.).lh(tight);
        let small = TextStyle::new(14. * u, 400.).lh(tight);
        let dim = |v: &str| text(v).font(small).color(p.dim);
        let copy_message = |value: &str| {
            copy(
                value,
                false,
                u,
                p,
                self.keys[i].clone(),
                self.copied
                    .as_ref()
                    .is_some_and(|(k, _)| k == &self.keys[i]),
            )
        };
        let foot = || {
            row()
                .w_full()
                .items_center()
                .h(if m.touch { 33. } else { FOOT_HEIGHT } * u)
        };
        let within = |inset: u8, body: El| {
            let mut group = col().w_full().pl(20. * inset as f32 * u);
            if inset > 0 && item.id.starts_with(crate::output::OURS) {
                group = group.child(
                    el().absolute(6. * u, 0.)
                        .h_full()
                        .w(2. * u)
                        .fill(p.fg.alpha(0.1)),
                );
            }
            group.child(body)
        };
        match &item.kind {
            Kind::User {
                text: v,
                files,
                extras,
                copy: copied,
                time,
                queued,
                lost,
            } => {
                let mut group = col().w_full();
                if !files.is_empty() || *extras > 0 {
                    let extra = (*extras > 0).then(|| {
                        format!(
                            "{extras} more attachment{}",
                            if *extras == 1 { "" } else { "s" }
                        )
                    });
                    group = group.child(
                        row()
                            .w_full()
                            .flex_wrap()
                            .justify_end()
                            .gap(6. * u)
                            .pb(6. * u)
                            .children(files.iter().chain(extra.iter()).map(|f| {
                                row()
                                    .items_center()
                                    .gap(6. * u)
                                    .px(10. * u)
                                    .py(6. * u)
                                    .radius(10. * u)
                                    .border(1., p.border)
                                    .child(glyph("tool-paperclip", 13. * u, p.dim))
                                    .child(text(f.as_str()).truncate().font(small).color(p.fg))
                            })),
                    );
                }
                if !v.trim().is_empty() {
                    let words = if v.contains(['[', '*', '_', '`', '\n']) {
                        self.markdown(i, false)
                    } else {
                        text(v.as_str())
                            .font(font.family(rune::Family::Named("System Font")).lh(m.line()))
                            .wrap()
                            .color(if self.dark { Color::WHITE } else { p.fg })
                            .selectable(true)
                    };
                    let bubble = col()
                        .max_w(((self.size.0 - 2. * self.side()) * 0.8).max(36. * u))
                        .px(16. * u)
                        .py(10. * u)
                        .radius(22. * u)
                        .fill(p.bubble)
                        .child(words);
                    group = group.child(row().w_full().justify_end().child(bubble));
                }
                if *queued && m.touch {
                    // The phone shows it waits, and steers nothing.
                    group = group.child(foot().justify_end().child(dim(if *lost { "Not sent" } else { "Queued" })))
                } else if *queued {
                    // A command waits for the turn at work (a message goes into it): × takes it back into the box, as Up does in
                    // the CLIs. Left with no turn to wait for, Send sends it.
                    let pill = |label: &'static str, code: u8, id: String| {
                        row()
                            .items_center()
                            .px(10. * u)
                            .h(22. * u)
                            .radius(11. * u)
                            .border(1., p.border)
                            .child(text(label).font(small).color(p.fg))
                            .on_press(move |s: &mut Chat, _: &mut Tx| (s.tell)(code, &id))
                    };
                    group = group.child(
                        foot()
                            .justify_end()
                            .gap(8. * u)
                            .child(dim(if *lost { "Not sent" } else { "Queued" }))
                            .children(lost.then(|| pill("Send", 13, item.id.clone())))
                            .child(pill("×", 14, item.id.clone()))
                            .children(copied.as_deref().map(|v| copy_message(v))),
                    )
                } else if copied.is_some() || time.is_some() {
                    group = group.child(
                        foot()
                            .justify_end()
                            .gap(4. * u)
                            .children(time.as_deref().map(dim))
                            .children(copied.as_deref().map(|v| copy_message(v))),
                    )
                }
                group
            }
            Kind::Text { muted, inset, .. } => col()
                .w_full()
                // Snap the first text inset down to the Retina pixel grid.
                .pt(if i == 0 {
                    (26. * u * 2.).floor() / 2. - 12. * u
                } else {
                    2. * u
                })
                .pb(2. * u)
                .pl(20. * u * *inset as f32)
                .child(self.markdown(i, *muted)),
            Kind::Plan { .. } => col()
                .w_full()
                .radius(14. * u)
                .border(1., p.border)
                .px(16. * u)
                .py(14. * u)
                .child(self.markdown(i, false)),
            Kind::Foot {
                copy: copied,
                time,
                worked,
                changed,
            } => {
                let mut line = foot().gap(5. * u);
                if let Some(v) = copied {
                    line = line.child(copy_message(v).offset(-6. * u, 0.))
                }
                if let Some(v) = time {
                    line = line.child(dim(v))
                }
                if let Some(w) = worked {
                    line = line.child(dim(&format!(
                        "{}Worked for {w}",
                        if time.is_some() { "· " } else { "" }
                    )))
                }
                if let Some(c) = changed {
                    line = line.child(el().grow(1.)).child(press(
                        row()
                            .gap(6. * u)
                            .child(dim(&format!(
                                "{} file{}",
                                c.files,
                                if c.files == 1 { "" } else { "s" }
                            )))
                            .children(counts(c.added, c.removed, p, small)),
                        &c.review,
                    ));
                }
                line
            }
            Kind::Line {
                parts,
                icon,
                inset,
                toggle,
                open,
                chevron,
                added,
                removed,
                state,
                shimmer,
            } => {
                let mut line = row().items_center().gap(6. * u).py(2. * u);
                if let Some(name) = icon {
                    line = line.child(row().size(16. * u, 16. * u).center().child(glyph(
                        name,
                        if m.touch { 16. } else { 14. } * u,
                        p.dim,
                    )))
                }
                // One text, cut at the chat's width: what follows it stays in sight, and a short first word is never what is cut.
                let mut said = String::new();
                let mut spans = vec![];
                for part in parts {
                    let from = said.len();
                    said.push_str(&part.text);
                    let span = Span::new(from, said.len());
                    if part.failed {
                        spans.push(span.color(p.red))
                    } else if part.strong {
                        spans.push(span.color(p.fg.alpha(0.85)).weight(500.))
                    } else if part.faint {
                        spans.push(span.color(p.dim.alpha(0.36)))
                    }
                }
                let letters = said.chars().count();
                let words = text(said).font(font).color(p.dim).spans(spans).truncate();
                line = line
                    .child(if *shimmer {
                        self.shine(words, letters)
                    } else {
                        words
                    })
                    .children(counts(*added, *removed, p, font));
                line = match state {
                    State::Runs => line
                        .child(glyph("tool-spinner", 12. * u, p.dim).rotate(
                            std::f32::consts::TAU * self.step as f32 / sheen::STEPS as f32,
                        )),
                    State::Failed => line.child(glyph(
                        "tool-circle-alert",
                        13. * u,
                        if *inset == 0 { p.dim } else { p.red },
                    )),
                    State::Done if *inset != 0 => line.child(glyph("tool-check", 12. * u, p.dim)),
                    _ => line,
                };
                if *chevron {
                    line = line.child(glyph("tool-chevron-right", 12. * u, p.dim).rotate(
                        if *open {
                            std::f32::consts::FRAC_PI_2
                        } else {
                            0.
                        },
                    ))
                }
                within(*inset, press(line, toggle))
            }
            Kind::Thought { text: v, inset } => within(
                *inset,
                text(v.as_str()).wrap().font(small.italic()).color(p.muted),
            ),
            Kind::Working { text: v, since } => {
                let Some(start) = since else {
                    return text(v.as_str()).font(font).color(p.dim);
                };
                let now = SystemTime::now()
                    .duration_since(UNIX_EPOCH)
                    .unwrap_or_default()
                    .as_secs_f64()
                    * 1000.;
                let v = format!("{v}{}", clock(now - start));
                let n = v.chars().count();
                self.shine(text(v).font(font).color(p.dim), n)
            }
            Kind::Divider { text: v } => {
                let rule = || el().grow(1.).h(1.).fill(p.border);
                row()
                    .w_full()
                    .gap(16. * u)
                    .py(12. * u)
                    .items_center()
                    .child(rule())
                    .child(dim(v).truncate())
                    .child(rule())
            }
            Kind::Banner { title, text: v } => col()
                .w_full()
                .px(14. * u)
                .py(10. * u)
                .radius(12. * u)
                .border(1., p.red.alpha(0.25))
                .fill(p.red.alpha(0.06))
                .child(
                    row()
                        .items_center()
                        .gap(6. * u)
                        .child(glyph("tool-circle-alert", 14. * u, p.red))
                        .child(
                            text(title.as_str())
                                .font(TextStyle::new(m.body, 500.))
                                .color(p.red),
                        ),
                )
                .child(text(v.as_str()).font(font).color(p.muted).wrap()),
            Kind::Detail {
                title,
                text: v,
                note,
                failed,
                inset,
            } => within(
                *inset,
                col()
                    .w_full()
                    .radius(10. * u)
                    .fill(p.code)
                    .px(12. * u)
                    .py(8. * u)
                    .gap(4. * u)
                    .children(title.as_deref().map(dim))
                    .child(
                        text(v.as_str())
                            .font(TextStyle::new(m.code, 400.).mono().lh(m.code * 1.6))
                            .color(if *failed { p.red } else { p.muted })
                            .wrap()
                            .selectable(true),
                    )
                    .children(note.as_deref().map(dim)),
            ),
            Kind::Note { text: v } => dim(v).wrap(),
        }
    }
    /// The words with the page's colour laid over them, faint at both ends of the band. The colour fills the words' own
    /// box and the band is placed inside it, so it never leaves them, whatever their font and width.
    fn shine(&self, words: El, n: usize) -> El {
        let page = Color::srgb(self.surface);
        let stops = sheen::stops(n, self.step).map(|(at, fade)| (at, page.alpha(fade)));
        let band = el()
            .pin(Some(0.), Some(0.), Some(0.), Some(0.))
            .linear_gradient(std::f32::consts::FRAC_PI_2, stops);
        row().shrink().child(row().shrink().child(words).child(band))
    }
}

#[cfg(test)]
mod tests {
    /// One that is not in the list draws nothing, and nothing says so.
    #[test]
    fn every_icon_drawn_is_there() {
        let drawn = include_str!("rows.rs").split("#[cfg(test)]").next().unwrap();
        let named = drawn.split("glyph(").skip(1).filter_map(|call| call.trim_start().strip_prefix('"')?.split('"').next());
        for name in named {
            assert!(super::asset(name).is_some(), "{name}");
        }
        assert!(super::asset("tool-spinner").is_some());
    }
}
