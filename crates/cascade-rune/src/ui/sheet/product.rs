use super::*;
use crate::product::Control::*;
use Action::Product;

fn picker(choose_scheme: bool, title: String, t: Theme) -> El {
    let key = if choose_scheme {
        "choose-scheme"
    } else {
        "choose-destination"
    };
    row()
        .key(key)
        .role("button")
        .label(if choose_scheme {
            tr("Scheme")
        } else {
            tr("Destination")
        })
        .h(30.)
        .w_full()
        .px(10.)
        .radius(8.)
        .fill(t.hover)
        .hover(t.hover)
        .items_center()
        .child(label(title, 13., 480., t.ink).truncate().min_w(0.).grow(1.))
        .child(glyph("down", 13., t.muted))
        .on_press(move |s: &mut State, tx: &mut Tx| {
            let p = &s.product;
            if p.active() {
                return;
            }
            let menu =
                if choose_scheme {
                    rune::PopupMenu::new().items(p.schemes.iter().map(|i| {
                        rune::PopupItem::new(i.clone(), i.clone()).checked(i == &p.scheme)
                    }))
                } else {
                    rune::PopupMenu::new().items(p.destinations.iter().map(|d| {
                        rune::PopupItem::new(field(d, "udid").to_owned(), destination(d))
                            .checked(d["udid"] == p.destination)
                    }))
                };
            tx.popup_menu(menu, key, move |s: &mut State, pick, tx| {
                if let Some(id) = pick {
                    s.act(
                        Product(if choose_scheme {
                            Scheme(id.into())
                        } else {
                            Destination(id.into())
                        }),
                        tx,
                    )
                }
            })
        })
}
fn destination(d: &Value) -> String {
    format!("{} · {}", field(d, "name"), field(d, "runtime"))
}
pub(super) fn view(s: &State, t: Theme, height: f32) -> El {
    let p = &s.product;
    let mut panel = panel(t, Sheet::Product, tr("Run"), 448., false)
        .padding(20.)
        .gap(10.)
        .child(label(tr("Build and Run"), 16., 610., t.ink))
        .child(label(&p.root, 12., 430., t.muted).truncate());
    if !p.scheme.is_empty() {
        panel = panel.child(picker(true, p.scheme.clone(), t))
    }
    if let Some(d) = p.destinations.iter().find(|d| d["udid"] == p.destination) {
        panel = panel.child(picker(false, destination(d), t))
    }
    let tail = p.tail();
    if !p.status.is_empty() || !tail.is_empty() {
        let max_lines = ((height - 300.).clamp(64., 200.) / 16.) as usize;
        let lines: Vec<_> = tail.lines().rev().take(max_lines).collect();
        let display = std::iter::once(p.status.as_str())
            .chain(lines.into_iter().rev())
            .collect::<Vec<_>>()
            .join("\n");
        panel = panel.child(
            col()
                .key("build-output")
                .w_full()
                .scroll(ScrollSpec::default())
                .h((height - 308.).clamp(64., 200.))
                .child(label(display, 12., 440., t.muted).wrap_anywhere()),
        )
    }
    let mut footer = row()
        .w_full()
        .items_center()
        .gap(8.)
        .child(flex())
        .child(t.button(tr("Close"), Action::Show(Sheet::Closed)));
    if p.active() {
        footer = footer.child(t.primary(tr("Stop"), Product(Stop)))
    } else if p.pending.is_none() {
        if p.destination.is_empty() {
            footer = footer.child(t.button(tr("Retry"), Product(Open)))
        } else {
            footer = footer.child(t.button(tr("Build"), Product(Start(false))));
            if p.runnable() {
                footer = footer.child(t.primary(tr("Run"), Product(Start(true))).key("product-run"))
            }
        }
    }
    panel.child(footer)
}
