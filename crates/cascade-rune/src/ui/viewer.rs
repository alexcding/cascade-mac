use super::*;
use crate::viewer::{Control::*, Viewer};
use Action::Screen;

fn pick_tab(s: &mut State, tx: &mut Tx) {
    let Some(v) = &s.viewer else { return };
    let menu = rune::PopupMenu::new().items(v.items.iter().map(|d| {
        rune::PopupItem::new(v.id(d).to_owned(), v.title(d)).checked(v.id(d) == v.selected)
    }));
    let page = s.model.page.clone();
    tx.popup_menu(menu, "choose-device", move |s: &mut State, pick, tx| {
        if s.model.page == page
            && let Some(id) = pick
        {
            s.act(Screen(Select(id.into())), tx);
        }
    });
}
fn remote_track(v: &Viewer, t: Theme, width: f32) -> El {
    let mut bar = t.toolbar_group().grow(1.).min_w(0.).key("remote-tab-track");
    if v.items.is_empty() {
        return bar
            .px(10.)
            .gap(6.)
            .child(glyph("globe", 16., t.muted))
            .child(
                label(tr("Paired Mac"), 13., 520., t.ink)
                    .truncate()
                    .min_w(0.)
                    .grow(1.),
            );
    }
    let room = width - 24. - 84. - if v.zooms { 66. } else { 0. };
    let limit = (1. + ((room - 126.) / 36.).floor()).max(1.) as usize;
    let compact = room < 120. * v.items.len() as f32;
    let selected = v
        .items
        .iter()
        .position(|x| v.id(x) == v.selected)
        .unwrap_or(0);
    let start = selected.saturating_sub(limit - 1);
    for (index, item) in v.items.iter().enumerate().skip(start).take(limit) {
        let id = v.id(item);
        let active = id == v.selected;
        let name = v.title(item);
        let mut tile = row()
            .h(30.)
            .radius(15.)
            .px(6.)
            .center()
            .gap(5.)
            .min_w(0.)
            .hover(t.hover)
            .child(glyph(
                Viewer::tab_symbol(item),
                15.,
                if active { t.ink } else { t.muted },
            ));
        if active {
            tile = tile.fill(t.hover);
        }
        if compact && index != selected {
            tile = tile.w(36.)
        } else {
            tile = tile.grow(1.).child(
                label(&name, 12.5, if active { 540. } else { 430. }, t.ink)
                    .truncate()
                    .min_w(0.)
                    .shrink(),
            );
        }
        bar = bar.child(
            click(tile, &name, Screen(Select(id.into())))
                .key(format!("remote-tab-{id}"))
                .help(&name)
                .a11y_selected(active),
        );
    }
    if limit < v.items.len() {
        bar = bar.child(
            row()
                .size(28., 28.)
                .center()
                .radius(14.)
                .key("choose-device")
                .role("button")
                .label(tr("All Paired Mac Tabs"))
                .focusable(true)
                .hit()
                .hover(t.hover)
                .child(glyph("down", 14., t.muted))
                .on_press(pick_tab),
        );
    }
    bar
}
fn controls(v: &Viewer, t: Theme, width: f32) -> El {
    let mut controls = row().w_full().gap(6.).h(48.).items_center();
    if v.remote() {
        controls = controls.child(remote_track(v, t, width));
        if v.zooms {
            let mut zoom = t.toolbar_group();
            for (key, name, factor) in [("zoom-out", tr("Zoom Out"), 0.8), ("zoom-in", tr("Zoom In"), 1.25)]
            {
                let mark = if factor < 1. {
                    el().w(12.).h(1.).fill(t.ink)
                } else {
                    glyph("plus-medium", 16., t.ink)
                };
                zoom = zoom.child(
                    click(
                        row()
                            .size(29., 28.)
                            .center()
                            .radius(14.)
                            .hover(t.hover)
                            .child(mark),
                        name,
                        Screen(Zoom(factor)),
                    )
                    .key(key)
                    .help(name),
                );
            }
            controls = controls.child(zoom);
        }
    } else {
        let selected = v
            .items
            .iter()
            .find(|d| v.id(d) == v.selected)
            .map(|d| v.title(d))
            .unwrap_or_else(|| tr("Simulator").to_owned());
        let picker = row()
            .key("choose-device")
            .grow(1.)
            .min_w(0.)
            .h(30.)
            .px(8.)
            .center_y()
            .gap(6.)
            .radius(8.)
            .hover(t.hover)
            .role("button")
            .label(tr("Choose Device"))
            .hit()
            .focusable(true)
            .child(
                label(selected, 13., 540., t.ink)
                    .truncate()
                    .min_w(0.)
                    .grow(1.),
            )
            .child(glyph("down", 14., t.muted))
            .on_press(pick_tab);
        controls = controls.child(picker);
        if !v.selected.is_empty() {
            controls = controls.child(t.button(tr("Home"), Screen(Home)))
        }
    }
    controls.child(
        t.toolbar_group()
            .child(
                t.icon("refresh", tr("Refresh"), Screen(Refresh))
                    .key("refresh-viewer"),
            )
            .child(
                t.icon("cross-small", tr("Close Viewer"), Screen(Toggle))
                    .key("close-viewer"),
            ),
    )
}

pub fn view(v: &Viewer, t: Theme, width: f32) -> El {
    let mut body = col()
        .key("viewer")
        .w_full()
        .grow(1.)
        .min_h(0.)
        .px(12.)
        .gap(6.)
        .child(controls(v, t, width));
    if v.fallback && v.error.is_empty() {
        body = body.child(
            label(
                tr("Showing snapshots. Refresh to retry live video."),
                12.,
                440.,
                t.muted,
            )
            .wrap(),
        )
    }
    if !v.error.is_empty() {
        body = body.child(label(&v.error, 12., 450., t.ink).wrap_anywhere())
    }
    let mut canvas = el()
        .key("screen-content")
        .grow(1.)
        .w_full()
        .min_h(0.)
        .radius(10.)
        .center()
        .on_layout_tx(|s: &mut State, [_, _, w, h], tx| {
            if let Some(v) = &mut s.viewer {
                v.resize(w, h);
                s.poll_viewer(tx)
            }
        });
    if let Some(pixels) = &v.pixels {
        canvas = canvas
            .pixels_fit(pixels, rune::SurfaceFit::Fit)
            .hit()
            .on_pointer_move_local(|s: &mut State, e, _| {
                if let Some(v) = &mut s.viewer {
                    v.point(e.x, e.y, e.w, e.h)
                }
            })
            .on_press(|s: &mut State, tx: &mut Tx| s.viewer_input(None, None, tx))
            .on_wheel(|s: &mut State, e, tx| {
                !e.cancelled && s.move_viewer((e.x, e.y), Some((e.dx, e.dy)), None, tx)
            })
            .on_magnify(|s: &mut State, e, tx| {
                !e.cancelled && s.move_viewer((e.x, e.y), None, Some(1. + f64::from(e.delta)), tx)
            });
        if v.remote() {
            canvas = canvas.on_drag(|s: &mut State, d, tx| {
                if d.cancelled || d.escaped {
                    return;
                }
                match d.phase {
                    rune::Phase::Down => {
                        d.data_xy = [d.x, d.y];
                        if let Some(v) = &mut s.viewer {
                            v.point(d.x, d.y, d.w, d.h);
                        }
                    }
                    rune::Phase::Move => {
                        let delta = (d.x - d.data_xy[0], d.y - d.data_xy[1]);
                        d.data_xy = [d.x, d.y];
                        s.move_viewer((d.start_x, d.start_y), Some(delta), None, tx);
                    }
                    rune::Phase::Up => {}
                }
            });
        }
    } else if !v.remote() && !v.items.is_empty() && v.selected.is_empty() {
        let mut devices = col().w_full().gap(5.);
        for d in &v.items {
            let booted = d["state"] == "booted";
            devices = devices.child(
                row()
                    .items_center()
                    .w_full()
                    .gap(10.)
                    .px(10.)
                    .h(44.)
                    .radius(9.)
                    .fill(t.surface)
                    .child(glyph("iphone", 18., t.muted))
                    .child(
                        label(v.title(d), 13., 480., t.ink)
                            .truncate()
                            .min_w(0.)
                            .grow(1.),
                    )
                    .child(t.button(
                        if booted { tr("View") } else { tr("Boot") },
                        Screen(Select(v.id(d).into())),
                    )),
            )
        }
        canvas = canvas.child(scroll("devices").w_full().h_full().child(devices))
    } else if v.error.is_empty() {
        canvas = canvas.child(label(tr("Connecting…"), 13., 440., t.muted))
    }
    body = body.child(canvas);
    if !v.remote() && v.input {
        body = body.child(
            row()
                .w_full()
                .items_center()
                .gap(6.)
                .child(
                    text_input(&v.text, TextStyle::new(13., 420.))
                        .key("device-text")
                        .label(tr("Send Text"))
                        .placeholder(tr("Type on device"), t.muted)
                        .single_line()
                        .h(28.)
                        .pt(6.)
                        .px(8.)
                        .grow(1.)
                        .min_w(0.)
                        .radius(8.)
                        .fill(t.control)
                        .color(t.ink)
                        .on_edit(|s: &mut State| &mut s.viewer.as_mut().unwrap().text)
                        .on_submit(|s: &mut State, tx| s.act(Screen(Type), tx)),
                )
                .child(t.button(tr("Send"), Screen(Type))),
        )
    }
    body.pb(12.)
}
