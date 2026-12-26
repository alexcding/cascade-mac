//! A diff drawn as the cards of a page: each file is a bordered card with a gap under it, and the application draws its
//! header, what stands between its hunks and its foot. A line's numbers, marker, words and cards are drawn here.
use super::*;
use gpui::Point;

/// A changed side's colours: its line, its line's numbers, and the words that changed.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct DiffTint {
    pub line: Hsla,
    pub number: Hsla,
    pub word: Hsla,
}

/// The measures and colours of a [`DiffSheet`].
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct DiffSheetLook {
    /// The space at the cards' sides.
    pub margin: Pixels,
    pub row_height: Pixels,
    /// One column of line numbers.
    pub gutter: Pixels,
    /// Where a line's text begins and ends in its cell; its marker stands before it.
    pub inset: Pixels,
    pub border: Hsla,
    pub background: Hsla,
    pub added: DiffTint,
    pub removed: DiffTint,
    /// The side of a split row that has no line.
    pub empty: Hsla,
    pub number: Hsla,
    pub number_hover: Hsla,
    pub marker: Hsla,
    pub selected: Hsla,
    pub selected_edge: Hsla,
    pub button: Hsla,
}

pub(super) type HunkRenderer = Rc<dyn Fn(&DiffFile, usize, &mut Window, &mut App) -> AnyElement>;
pub(super) type MenuHandler = Rc<dyn Fn(&DiffLinePosition, Point<Pixels>, &mut Window, &mut App)>;
pub(super) type MarkRenderer = Rc<dyn Fn() -> AnyElement>;

/// How [`Diff::sheet`] draws. Use with soft wrap and [`DiffState::with_feet`].
#[derive(Clone)]
pub struct DiffSheet {
    look: DiffSheetLook,
    pub(super) header: FileRenderer,
    hunk: HunkRenderer,
    foot: FileRenderer,
    menu: Option<MenuHandler>,
    unended: Option<MarkRenderer>,
}

impl DiffSheet {
    /// `header`, `hunk` (by its index) and `foot` draw a whole row each, the header and the foot with the cards' margins.
    /// None of them may read the [`DiffState`].
    pub fn new(
        look: DiffSheetLook,
        header: impl Fn(&DiffFile, &mut Window, &mut App) -> AnyElement + 'static,
        hunk: impl Fn(&DiffFile, usize, &mut Window, &mut App) -> AnyElement + 'static,
        foot: impl Fn(&DiffFile, &mut Window, &mut App) -> AnyElement + 'static,
    ) -> Self {
        Self {
            look,
            header: Rc::new(header),
            hunk: Rc::new(hunk),
            foot: Rc::new(foot),
            menu: None,
            unended: None,
        }
    }
    /// Called with a right click on a line, and where it was.
    pub fn on_menu(
        mut self,
        menu: impl Fn(&DiffLinePosition, Point<Pixels>, &mut Window, &mut App) + 'static,
    ) -> Self {
        self.menu = Some(Rc::new(menu));
        self
    }
    /// What stands at the end of a last line without a newline.
    pub fn unended(mut self, mark: impl Fn() -> AnyElement + 'static) -> Self {
        self.unended = Some(Rc::new(mark));
        self
    }
    pub(super) fn row_height(&self) -> Pixels {
        self.look.row_height
    }
}

/// The row, or none for one the diff draws as it always does.
pub(super) fn render(
    row: &DisplayRow,
    sheet: &DiffSheet,
    code: &Rc<CodePresentation>,
    window: &mut Window,
    cx: &mut App,
) -> Option<AnyElement> {
    let look = &sheet.look;
    let body = |inner: AnyElement| {
        div()
            .mx(look.margin)
            .border_x_1()
            .border_color(look.border)
            .bg(look.background)
            .child(inner)
            .into_any_element()
    };
    Some(match row {
        DisplayRow::File(file) => {
            let ixs = code.annotations.files.get(code.files[*file].path()).cloned();
            let cards = cards(&ixs.unwrap_or_default(), code, window, cx);
            v_flex()
                .w_full()
                .child(file_header_bar(
                    *file,
                    code,
                    HeaderPlacement::resolve(code.state.read(cx), &code.files, *file),
                    window,
                    cx,
                ))
                .children((!cards.is_empty()).then(|| body(v_flex().children(cards).into_any_element())))
                .into_any_element()
        }
        DisplayRow::Foot(file) => (sheet.foot)(&code.files[*file], window, cx),
        DisplayRow::Notice(file) => {
            let file = &code.files[*file];
            body(code.notice.as_ref().and_then(|render| render(file, window, cx))?)
        }
        DisplayRow::Hunk { file, hunk } => body((sheet.hunk)(&code.files[*file], *hunk, window, cx)),
        DisplayRow::Code { file, original, modified, changed } => {
            let (file, original, modified, changed) = (*file, *original, *modified, *changed);
            if code.mode == DiffMode::Split {
                // A line that wraps has the other's colours go down as far, but not past it, along its cards.
                let even = [(DiffSide::Original, original), (DiffSide::Modified, modified)].iter()
                    .all(|(side, ix)| ix.is_none_or(|ix| !code.annotations.lines.contains_key(&code.position(file, *side, ix))));
                body(
                    h_flex()
                        .w_full()
                        .items_stretch()
                        .child(half(file, DiffSide::Original, original, &[(DiffSide::Original, original)], changed, even, sheet, code, window, cx)
                            .border_r_1().border_color(look.border))
                        .child(half(file, DiffSide::Modified, modified, &[(DiffSide::Modified, modified)], changed, even, sheet, code, window, cx))
                        .into_any_element(),
                )
            } else {
                let (side, ix) = if modified.is_some() { (DiffSide::Modified, modified) } else { (DiffSide::Original, original) };
                let numbers = [(DiffSide::Original, original), (DiffSide::Modified, modified)];
                body(half(file, side, ix, &numbers, changed, true, sheet, code, window, cx).into_any_element())
            }
        }
        _ => return None,
    })
}

fn cards(ixs: &[usize], code: &CodePresentation, window: &mut Window, cx: &mut App) -> Vec<AnyElement> {
    let Some(render) = &code.annotation_content else { return Vec::new() };
    ixs.iter()
        .map(|ix| {
            let annotation = &code.annotations.items[*ix];
            div().id(annotation.id.clone()).w_full().child(render(annotation, window, cx)).into_any_element()
        })
        .collect()
}

/// One cell: a line under its numbers, with its cards.
#[allow(clippy::too_many_arguments)]
fn half(
    file: usize,
    side: DiffSide,
    ix: Option<usize>,
    numbers: &[(DiffSide, Option<usize>)],
    changed: bool,
    even: bool,
    sheet: &DiffSheet,
    code: &Rc<CodePresentation>,
    window: &mut Window,
    cx: &mut App,
) -> Stateful<Div> {
    let look = &sheet.look;
    let cell = |id: ElementId| v_flex().id(id).flex_1().flex_basis(px(0.)).min_w_0();
    let Some(ix) = ix else {
        return cell("none".into()).bg(look.empty).min_h(look.row_height);
    };
    let document = &code.files[file];
    let selected = code.is_selected(file, side, ix)
        || (!changed && numbers.iter().any(|(side, ix)| ix.is_some_and(|ix| code.is_selected(file, *side, ix))));
    let tint = changed.then_some(if side == DiffSide::Original { look.removed } else { look.added });
    let line_bg = if selected { look.selected } else { tint.map_or(look.background, |t| t.line) };
    let number_bg = if selected { look.selected } else { tint.map_or(look.background, |t| t.number) };
    let position = code.position(file, side, ix);

    // An unchanged unified row shows one source line for both sides: follow the side a text selection started on.
    let line = &document.lines(side)[ix];
    let (text_side, text_ix) = match selection::selected_source_range(&code.selection, cx) {
        Some((at, other, _)) if numbers.len() > 1 && !changed && at == file && other != side && line.counterpart().is_some() => {
            (other, line.counterpart().unwrap_or(ix))
        }
        _ => (side, ix),
    };
    let shown = &document.lines(text_side)[text_ix];
    let presentation = code.presentations.get(file).and_then(Option::as_ref);
    let syntax = presentation
        .filter(|_| code.syntax_highlight)
        .map(|p| p.syntax_highlights(shown, text_side, text_ix, cx.theme().highlight_theme.as_ref()))
        .unwrap_or_default();
    let marks = match (tint, presentation) {
        (Some(tint), Some(p)) => p.inline_changes(shown, text_side, text_ix).map(|range| (range, tint.word)).collect(),
        _ => Vec::new(),
    };
    let text = CodeText::new(
        ("code", 0usize).into(),
        document.clone(),
        file,
        text_side,
        text_ix,
        0..shown.display().len(),
        syntax,
        code.selection.clone(),
        code.geometry.clone(),
    )
    .marks(marks);

    let ends = selected && code.selected.as_ref().is_some_and(|s| s.is_last(&code.files, file, side, ix));
    let button = code.on_add_annotation.is_some().then(|| {
        let state = code.state.clone();
        let from = position.clone();
        div()
            .id(("add-annotation", ix))
            .test_support()
            .absolute()
            .top(px(1.))
            .left(px(-11.))
            .w(px(22.))
            .h(look.row_height - px(2.))
            .flex()
            .items_center()
            .justify_center()
            .rounded(px(6.))
            .bg(look.button)
            .text_color(gpui::white())
            .cursor_pointer()
            .when(!ends, |this| this.opacity(0.).group_hover("diff-line", |this| this.opacity(1.)))
            .when(selected, |this| this.keep_text_selection("keep-text-selection"))
            .role(gpui::accesskit::Role::Button)
            .aria_label(t!("Diff.AddAnnotation", line = position.line()).to_string())
            .child(Icon::new(IconName::Plus).size(px(14.)))
            .on_mouse_down(MouseButton::Left, move |event, window, cx| {
                cx.stop_propagation();
                state.update(cx, |state, cx| state.begin_annotation(from.clone(), event.modifiers.shift, window, cx))
            })
    });
    let overlay = code.line_overlay.clone().and_then(|render| {
        numbers.iter().filter(|(at, _)| !changed || *at == side).filter_map(|(side, ix)| Some(code.position(file, *side, (*ix)?)))
            .find_map(|position| render(&position, window, cx))
    });
    let ending = &document.source(side)[line.content_end()..line.source().end];
    let unended = ending.is_empty().then(|| sheet.unended.as_ref().map(|mark| mark())).flatten();
    let marker = match (changed, side) {
        (false, _) => "",
        (true, DiffSide::Original) => "-",
        (true, DiffSide::Modified) => "+",
    };
    let (menu, menu_at) = (sheet.menu.clone(), position.clone());
    let (drag, drag_to) = (code.state.clone(), position.clone());
    let row = h_flex()
        .id("line-row")
        .group("diff-line")
        .w_full()
        .min_h(look.row_height)
        .items_stretch()
        .font_family(code.font_family.clone())
        .text_size(code.font_size)
        .line_height(look.row_height)
        .whitespace_normal()
        .bg(line_bg)
        .when_some(code.on_line_hover.clone(), |this, handler| {
            let position = position.clone();
            this.on_hover(move |hovered, window, cx| handler(hovered.then_some(&position), window, cx))
        })
        .when_some(menu, |this, menu| {
            this.on_mouse_down(MouseButton::Right, move |event, window, cx| {
                cx.stop_propagation();
                menu(&menu_at, event.position, window, cx)
            })
        })
        .on_mouse_move(move |event, _, cx| {
            if event.pressed_button == Some(MouseButton::Left) {
                drag.update(cx, |state, cx| state.drag_annotation(drag_to.clone(), cx))
            }
        })
        .children(numbers.iter().enumerate().map(|(at, (side, ix))| {
            number(file, *side, *ix, number_bg, (selected && at == 0).then_some(look.selected_edge), look, code)
        }))
        .child(
            div()
                .relative()
                .flex_1()
                .min_w_0()
                .px(look.inset)
                .child(
                    div()
                        .id("source")
                        .test_support()
                        .w_full()
                        .min_h(look.row_height)
                        .role(gpui::accesskit::Role::Label)
                        .aria_value(shown.text().clone())
                        .when_some(code.text_cursor, |this, cursor| this.cursor(cursor))
                        .child(text),
                )
                .child(div().absolute().top_0().left(px(8.)).text_color(look.marker).child(marker))
                .children(unended.map(|mark| div().absolute().bottom_0().right(px(6.)).h(look.row_height).flex().items_center().child(mark)))
                .children(overlay)
                .children(button),
        );

    let mut ixs = Vec::new();
    for (side, ix) in numbers.iter().filter(|(at, _)| !changed || *at == side) {
        if let Some(ix) = ix && let Some(found) = code.annotations.lines.get(&code.position(file, *side, *ix)) {
            ixs.extend(found);
        }
    }
    let cards = cards(&ixs, code, window, cx);
    let gutters = look.gutter * numbers.len() as f32;
    // Its colours go on behind its cards.
    let behind = tint.map_or(look.background, |t| t.number);
    let under = tint.map_or(look.background, |t| t.line);
    cell((if side == DiffSide::Original { "old" } else { "new" }, ix).into())
        .bg(look.background)
        .child(row.when(even && cards.is_empty(), |this| this.flex_grow_1()))
        .when(!cards.is_empty(), |this| {
            this.child(
                h_flex()
                    .w_full()
                    .items_stretch()
                    .child(div().w(gutters).flex_shrink_0().bg(behind))
                    .child(v_flex().flex_1().min_w_0().bg(under).children(cards)),
            )
        })
}

#[allow(clippy::too_many_arguments)]
fn number(
    file: usize,
    side: DiffSide,
    ix: Option<usize>,
    background: Hsla,
    edge: Option<Hsla>,
    look: &DiffSheetLook,
    code: &CodePresentation,
) -> AnyElement {
    let hover = look.number_hover;
    let cell = div()
        .id(if side == DiffSide::Original { "old-gutter" } else { "new-gutter" })
        .relative()
        .flex_shrink_0()
        .w(look.gutter)
        .bg(background)
        .text_color(if background == look.background { look.number } else { look.number_hover })
        .children(edge.map(|edge| div().absolute().left_0().top_0().bottom_0().w(px(2.)).bg(edge)));
    let Some(ix) = ix else { return cell.into_any_element() };
    let position = code.position(file, side, ix);
    let (down, moved, dragged) = (code.state.clone(), code.state.clone(), position.clone());
    cell.cursor_pointer()
        .text_center()
        .hover(move |this| this.text_color(hover))
        .role(gpui::accesskit::Role::Button)
        .aria_label(t!("Diff.SelectLine", side = side_label(side), line = position.line()).to_string())
        .child(position.line().to_string())
        .on_mouse_down(MouseButton::Left, move |event, window, cx| {
            down.update(cx, |state, cx| state.begin_line_selection(position.clone(), event.modifiers.shift, window, cx))
        })
        .on_mouse_move(move |event, _, cx| {
            if event.pressed_button == Some(MouseButton::Left) {
                moved.update(cx, |state, cx| state.drag_line_selection(dragged.clone(), cx))
            }
        })
        .into_any_element()
}
