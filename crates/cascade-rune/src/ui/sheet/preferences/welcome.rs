//! The setup assistant shares live status and hook actions with Integrations.
use super::*;
use Action::{SetupPage, Show};
pub(in crate::ui::sheet) fn view(m: &Model, t: Theme, w: f32, h: f32) -> El {
    let index = m.form.setup_page;
    let (symbol, title, subtitle) = match index {
        1 => (
            "tool-terminal",
            tr("Check your tools"),
            tr("Install the tools you need, then click Refresh. GitHub and Jira use their command-line tools. Agents are optional."),
        ),
        2 => (
            "bell",
            tr("Install agent hooks"),
            tr("Hooks report when an agent starts and finishes a turn. You can change them later in Settings → Integrations."),
        ),
        3 => (
            "commit",
            tr("You’re ready"),
            tr("Add a project to start a session, or open a standalone chat."),
        ),
        _ => (
            "display",
            tr("Welcome to Cascade"),
            tr("Your pull requests, tickets, and coding agents in one workspace."),
        ),
    };
    let mut page = col()
        .key(format!("setup-{index}"))
        .w_full()
        .padding(26.)
        .gap(12.)
        .items_center()
        .child(
            el().size(60., 60.)
                .radius(16.)
                .fill(t.accent.alpha(0.12))
                .center()
                .child(glyph(symbol, 34., t.accent)),
        )
        .child(label(title, 20., 610., t.ink))
        .child(label(subtitle, 13., 430., t.muted).wrap());
    page = match index {
        1 => tools(m, t, page).child(
            t.push_button(
                tr("Refresh"),
                SetupPage(1),
                false,
                m.requests.pending.contains_key(&Read::Tools),
            )
            .key("welcome-refresh"),
        ),
        2 => integrations::workflow(m, t, page),
        3 => page
            .child(t.primary(tr("New Project…"), Show(Sheet::Project)))
            .child(t.button(tr("New Chat"), Show(Sheet::Chat))),
        _ => {
            let mut points = col().w_full().px(22.).py(12.).gap(18.);
            for (icon, title, details) in [
                (
                    "terminal",
                    tr("Use the tools you already know"),
                    tr("Use your installed tools and existing sign-ins. Choose Shell only to work without an agent."),
                ),
                (
                    "branch",
                    tr("One session per worktree"),
                    tr("Each session has its own Git worktree and terminal. Start from a branch, pull request or Jira ticket."),
                ),
                (
                    "bell",
                    tr("See which session needs you"),
                    tr("Agent hooks update the sidebar when a session needs attention."),
                ),
            ] {
                points = points.child(
                    row()
                        .w_full()
                        .gap(14.)
                        .child(glyph(icon, 21., t.accent))
                        .child(
                            col()
                                .grow(1.)
                                .min_w(0.)
                                .gap(4.)
                                .child(label(title, 13., 600., t.ink))
                                .child(label(details, 12., 430., t.muted).wrap()),
                        ),
                )
            }
            page.child(points).child(
                label(
                    tr("You can skip setup and return later from the Help menu."),
                    12.,
                    420.,
                    t.muted,
                )
                .wrap(),
            )
        }
    };
    let mut foot = row().w_full().items_center().padding(14.).gap(8.);
    if index > 0 {
        foot = foot.child(t.button(tr("Back"), SetupPage(index - 1)).key("welcome-back"))
    }
    foot = foot
        .child(flex())
        .child(row().gap(6.).children((0..4).map(|i| {
            el().size(6., 6.)
                .radius(3.)
                .fill(if i == index { t.accent } else { t.selected })
        })))
        .child(flex());
    if index < 3 {
        foot = foot.child(
            t.button(tr("Skip Setup"), Show(Sheet::Closed))
                .key("welcome-skip"),
        )
    }
    foot = foot.child(
        t.primary(
            if index == 3 { tr("Done") } else { tr("Continue") },
            if index == 3 {
                Show(Sheet::Closed)
            } else {
                SetupPage(index + 1)
            },
        )
        .key("welcome-next"),
    );
    panel(t, Sheet::Welcome, title, 620f32.min(w - 32.), false)
        .h(580f32.min(h - 32.))
        .child(scroll(&format!("welcome-page-{index}")).child(page))
        .child(alert(m, t))
        .child(rule(t))
        .child(foot.disabled(m.requests.busy))
}
