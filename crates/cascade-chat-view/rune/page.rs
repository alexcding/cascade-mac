//! Deterministic snapshots of the same Rune tree the native hosts present.
use cascade_chat_view::{
    Item, MAC_FONT_SMOOTHING, Metrics,
    rune_chat::{self, Chat},
};
#[cfg(feature = "review")]
fn review() {
    use cascade_chat_view::{native::Page, review::Review};
    use std::{cell::Cell, rc::Rc, sync::Arc};
    let spec = rune::AppSpec::new(
        "Cascade Review",
        viewport(),
        Review::blank,
        <Review as Page>::view,
    );
    spec.with_init(|| {
        let summary = std::env::var_os("SUMMARY").is_some();
        let method = if summary {
            "pullRequests.conversation"
        } else {
            "pullRequests.changes"
        };
        let id = Rc::new(Cell::new(0));
        let request = id.clone();
        let mut page = Review::new(
            std::env::var_os("DARK").is_some(),
            "",
            move |v| {
                if v["method"] == method {
                    request.set(v["id"].as_u64().unwrap())
                }
            },
            Arc::new(|| {}),
        );
        page.resize(viewport());
        page.show(summary);
        let data =
            std::fs::read_to_string(std::env::var_os("REVIEW").unwrap()).expect("read REVIEW");
        page.reply(id.get(), true, &data);
        page.changed(&mut rune::Tx::default());
        page
    })
    .font_smoothing(MAC_FONT_SMOOTHING)
    .run();
}
fn main() {
    #[cfg(feature = "review")]
    if std::env::var_os("REVIEW").is_some() {
        return review();
    }
    let phone = std::env::var_os("PHONE").is_some();
    let mut started = None;
    let wait = std::env::var_os("WAIT_MEDIA").is_some();
    rune_chat::spec()
        .with_init(move || {
            let dark = std::env::var_os("DARK").is_some();
            let metrics = if phone { Metrics::PHONE } else { Metrics::MAC };
            let mut chat = Chat::new(metrics, |_, _| {});
            let size = viewport();
            chat.configure(
                size,
                dark,
                if dark {
                    if phone { 0 } else { 0x1e1e1e }
                } else {
                    0xffffff
                },
                metrics.body,
            );
            let json = std::env::var_os("ITEMS")
                .map(|file| std::fs::read_to_string(file).expect("read ITEMS"))
                .unwrap_or_else(|| include_str!("conversation.json").into());
            chat.set(Item::list(&json), true);
            chat
        })
        // Give independent math and image workers time to publish their
        // results. Virtual --at time advances without waiting for a worker.
        .settle_ready(std::time::Duration::from_secs(3), move |_| {
            !wait
                || started
                    .get_or_insert_with(std::time::Instant::now)
                    .elapsed()
                    .as_millis()
                    >= 900
        })
        .font_smoothing(if phone {
            rune::FontSmoothing::WindfoilChromium
        } else {
            MAC_FONT_SMOOTHING
        })
        .run();
}

fn viewport() -> (f32, f32) {
    std::env::args()
        .skip_while(|x| x != "--size")
        .nth(1)
        .and_then(|s| {
            let (w, h) = s.split_once('x')?;
            Some((w.parse().ok()?, h.parse().ok()?))
        })
        .unwrap_or((780., 780.))
}
