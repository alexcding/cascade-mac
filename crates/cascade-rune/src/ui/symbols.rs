//! Original board marks and Lucide glyphs from lucide-static 0.468.0. See icons/LICENSE.
use super::*;
use std::sync::OnceLock;

fn artwork(name: &str, size: f32) -> Option<&'static rune::OwnedIcon> {
    macro_rules! svg {
        ($id:literal) => {{
            // Keep small glyphs legible and use a light stroke at toolbar sizes.
            // SVGs stay unmodified on disk. Cache both optical weights separately.
            static ICONS: [OnceLock<rune::OwnedIcon>; 2] = [OnceLock::new(), OnceLock::new()];
            let small = size <= 16.;
            ICONS[small as usize].get_or_init(|| {
                let source = include_str!(concat!("../../icons/", $id, ".svg"));
                let stroke = if small { "1.55" } else { "1.35" };
                rune::OwnedIcon::svg(
                    format!("{}-{stroke}", $id),
                    source.replace(
                        r#"stroke-width="2""#,
                        &format!(r#"stroke-width="{stroke}""#),
                    ),
                )
            })
        }};
    }
    Some(match name {
        "default-tick" => svg!("default-tick"),
        "drive" => svg!("drive"),
        "voice-pointer" => svg!("voice-pointer"),
        "board-move" => svg!("board-move"),
        "board-story" => svg!("board-story"),
        "board-task" => svg!("board-task"),
        "board-bug" => svg!("board-bug"),
        "board-priority-1" => svg!("board-priority-1"),
        "board-priority-2" => svg!("board-priority-2"),
        "board-priority-3" => svg!("board-priority-3"),

        "minus-circle" => svg!("minus-circle"),
        "sun" => svg!("sun"),
        "moon" => svg!("moon"),
        "sliders" => svg!("sliders-horizontal"),
        "arrow-down" => svg!("arrow-down"),
        "arrow-up" => svg!("arrow-up"),
        "atom" => svg!("atom"),
        "bell" => svg!("bell"),
        "book" => svg!("book"),
        "cube" => svg!("box"),
        "briefcase" => svg!("briefcase"),
        "camera" => svg!("camera"),
        "check" => svg!("check"),
        "down" => svg!("chevron-down"),
        "back" => svg!("chevron-left"),
        "chevron-right" => svg!("chevron-right"),
        "switch" => svg!("chevrons-up-down"),
        "commit" => svg!("circle-check"),
        "icloud" => svg!("cloud"),
        "cpu" => svg!("cpu"),
        "difference-modified" => svg!("diff"),
        "add-file" => svg!("file-plus"),
        "file-text" => svg!("file-text"),
        "folder-2" => svg!("folder"),
        "github" => {
            static ICON: OnceLock<rune::OwnedIcon> = OnceLock::new();
            ICON.get_or_init(|| rune::OwnedIcon::svg("github", include_str!(
                "../../../../macos/web/chat/vendor/synara/apps/web/public/central-icons-fill/github.svg"
            )))
        }
        "branch" => svg!("git-branch"),
        "globe" => svg!("globe"),
        "hammer" => svg!("hammer"),
        "hand" => svg!("hand"),
        "headphones" => svg!("headphones"),
        "heart" => svg!("heart"),
        "history" => svg!("history"),
        "tray" => svg!("inbox"),
        "keyboard" => svg!("keyboard"),
        "laptop" => svg!("laptop"),
        "board" => svg!("layout-grid"),
        "leaf" => svg!("leaf"),
        "link" => svg!("link"),
        "envelope" => svg!("mail"),
        "map" => svg!("map"),
        "arrows-hide" => svg!("maximize-2"),
        "message" | "bubble-text" => svg!("message-circle"),
        "quote.bubble" => svg!("message-square-quote"),
        "chat-bubbles" => svg!("messages-square"),
        "restore" => svg!("minimize-2"),
        "display" => svg!("monitor"),
        "network" => svg!("network"),
        "paintbrush" => svg!("paintbrush"),
        "sidebar-simple-left-wide" => svg!("panel-left"),
        "sidebar-simple-right-wide" => svg!("panel-right"),
        "phone" => svg!("phone"),
        "plus-medium" => svg!("plus"),
        "printer" => svg!("printer"),
        "antenna.radiowaves.left.and.right" => svg!("radio"),
        "arrow-rotate-counter-clockwise" | "refresh" => svg!("rotate-cw"),
        "magnifying-glass" => svg!("search"),
        "paperplane" => svg!("send"),
        "server.rack" => svg!("server"),
        "gear" | "settings-gear-1" => svg!("settings"),
        "shield" => svg!("shield"),
        "iphone" => svg!("smartphone"),
        "stop" => svg!("square"),
        "compose-pencil" => svg!("square-pen"),
        "tool-terminal" => svg!("square-terminal"),
        "star" => svg!("star"),
        "terminal" => svg!("terminal"),
        "tickets" => svg!("ticket"),
        "warning" => svg!("triangle-alert"),
        "person" => svg!("user"),
        "person.2" => svg!("users"),
        "cross-small" => svg!("x"),
        "bolt" => svg!("zap"),
        "pull-agent" => svg!("pull-agent"),
        "pull-sort" => svg!("pull-sort"),
        "pull-filter" => svg!("pull-filter"),
        "pull-request" => svg!("git-pull-request"),
        "clock" => svg!("clock"),
        "captions" => svg!("captions"),
        "volume-2" => svg!("volume-2"),
        "volume-x" => svg!("volume-x"),
        "microphone" => svg!("microphone"),
        "audio-lines" => svg!("audio-lines"),
        "puzzle" => svg!("puzzle"),
        "external-link" => svg!("external-link"),
        "play" => svg!("play"),
        "pin" => svg!("pin"),
        "pin-off" => svg!("pin-off"),
        "trash-2" => svg!("trash-2"),
        "ellipsis" => svg!("ellipsis"),
        "git-fork" => svg!("git-fork"),
        "folder-open" => svg!("folder-open"),
        "save" => svg!("save"),
        "copy" => svg!("copy"),
        "split" => svg!("split"),
        "git-merge" => svg!("git-merge"),
        "check-check" => svg!("check-check"),
        _ => return None,
    })
}

pub fn glyph(name: &str, size: f32, color: Color) -> El {
    if let Some(icon) = artwork(name, size) {
        rune::icon(icon.clone(), size).color(color)
    } else {
        cascade_chat_view::rune_chat::glyph(name, size, color)
    }
}

pub(super) fn project(name: &str, ink: Color) -> El {
    glyph(
        if artwork(name, 16.).is_some() {
            name
        } else {
            "folder-2"
        },
        16.,
        ink,
    )
}

pub(super) fn agent(provider: &str, t: Theme) -> El {
    use rune::OwnedIcon;
    static CODEX: OnceLock<OwnedIcon> = OnceLock::new();
    static CLAUDE: OnceLock<OwnedIcon> = OnceLock::new();
    let (icon, src, color) = match provider {
        "codex" => (
            &CODEX,
            include_str!(
                "../../../../macos/Resources/Assets.xcassets/AgentCodex.imageset/AgentCodex.svg"
            ),
            t.codex,
        ),
        "claudeAgent" => (
            &CLAUDE,
            include_str!(
                "../../../../macos/Resources/Assets.xcassets/AgentClaude.imageset/AgentClaude.svg"
            ),
            t.claude,
        ),
        _ => return el(),
    };
    let image = icon.get_or_init(|| OwnedIcon::svg(provider, src.replace("#000", "currentColor")));
    rune::icon(image.clone(), 15.).color(color)
}

pub(super) fn file(m: &Model, name: &str, size: f32, t: Theme) -> El {
    match m.icons.get(name, !t.dark) {
        Some(icon) => el()
            .size(size, size)
            .pixels_fit(icon, rune::SurfaceFit::Fit),
        None => glyph("file-text", size, t.muted),
    }
}
