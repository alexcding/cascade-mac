"""Render sample screens through Rune, without starting Cascade's backend."""
import json
from pathlib import Path
import subprocess
import sys

ROOT = Path(__file__).resolve().parent
OUT = ROOT / "target" / "comparison"
SCREENS = {
    **({"web-prompt": ("web-prompt", [])} if sys.platform == "darwin" else {}),
    "web-search": ("web-search", []),
    "downloads": ("downloads", []),
    "live-call": ("live-call", []),
    "screen-sharing": ("screen-sharing", []),
    "start-call": ("voice", ["talk"]),
    "pairing": ("pairing", []),
    "automation-editor": ("automation", []),
    "statuses": ("statuses", []),
    "previews": ("previews", []),
    "pinned": ("pinned", []),
    "shortcuts-held": ("shortcuts-held", []),
    "git-client": ("git-client", ["bottom"]),
    "shortcut-presets": ("preset-settings", ["bottom"]),
    "settings-notifications": ("dashboard", ["account", "account-settings", "bottom"]),
    "remove-task": ("removal", []),
    "branch-picker": ("dashboard", ["new-task","base-chip"]),
    "existing-branch": ("dashboard", ["new-task","base-chip","project-composer-branch-mode"]),
    "search-results": ("search-results", []),
    "overview": ("dashboard", []),
    "paired": ("paired", []),
    "paired-create": ("paired-create", []),
    "paired-remove": ("paired-remove", []),
    "voice-result": ("voice-result", []),
    "build-output": ("build-output", []),
    "dictating": ("dictating", []),
    "voice": ("voice", []),
    "voice-reminders": ("voice-reminders", []),
    "settings-voice-bottom": ("dashboard", ["account", "account-settings", "settings-voice", "bottom"]),
    **({"voice-privacy": ("voice-privacy", [])} if sys.platform == "darwin" else {}),
    "devices": ("devices", []),
    "welcome": ("welcome", []),
    "welcome-tools": ("welcome", ["welcome-next"]),
    "welcome-hooks": ("welcome", ["welcome-next", "welcome-next"]),
    "welcome-done": ("welcome", ["welcome-next", "welcome-next", "welcome-next"]),
    "documents": ("documents", []),
    "find-file": ("find-file", []),
    "clear": ("clear", []),
    "task-reply": ("task-reply", []),
    "task-commands": ("task-commands", []),
    "task-files": ("task-files", []),
    "model-switcher": ("model-switcher", []),
    "terminal-models": ("task-reply", ["model-picker", "model-star-0"]),
    "product": ("product", []),
    "paired-terminal": ("paired-terminal", []),
    "paired-tabs": ("paired-tabs", []),
    "account-hover": ("allowances", ["account","hover:mobile-app"]),
    "paired-transcript": ("paired-transcript", []),
    "tasks-hover": ("dashboard", ["hover:group-tasks"]),
    "project-hover": ("dashboard", ["hover:group-Atlas"]),
    "account": ("dashboard", ["account"]),
    "project-settings": ("dashboard", ["edit-Atlas"]),
    "tasks-collapsed": ("dashboard", ["group-tasks"]),
    "reviews-usage": ("allowances", ["reviews-usage"]),
    "session-board": ("dashboard", ["sessions-board"]),
    "tickets": ("ticket-list", []),
    "attachments": ("attachments", []),
    "project-removal": ("project-removal", []),
    "peer-handoff": ("peer-handoff", []),
    "cli-picker": ("cli-picker", []),
    "cli-text": ("cli-text", []),
    "cli-search": ("cli-search", []),
    "pane-terminal": ("pane-terminal", []),
    "pane-chat": ("pane-chat", []),
    "pane-thread": ("pane-thread", []),
    "pane-approval": ("pane-approval", []),
    "pane-question": ("pane-question", []),
    "ticket-others": ("ticket-list", ["ticket-others"]),
    "ticket-blocked": ("ticket-list", ["ticket-filter-blocked"]),
    "ticket-urgent": ("ticket-list", ["ticket-filter-urgent"]),
    "ticket-task": ("ticket-list", ["ticket-Atlas-ATL-51"]),
    "sprint": ("dashboard", ['nav-Board("Atlas")']),
    "sprint-hover": ("dashboard", ['nav-Board("Atlas")', "hover:ticket-Atlas-ATL-51"]),
    "sprint-end": ("dashboard", ['nav-Board("Atlas")', "board-right"]),
    "pulls": ("dashboard", ["nav-Pulls"]),
    "assigned": ("dashboard", ["nav-Pulls", "pull-assigned"]),
    "summary": ("review", []),
    "pull-rename": ("review", ["pull-request-rename"]),
    "pull-merge": ("review", ["pull-request-merge"]),
    "pull-agent": ("review", ["pull-request-agent"]),
    "review-changes": ("review", ["review-changes"]),
    "automations": ("automation-list", []),
    "automation-templates": ("automation-templates", []),
    "automation-schedule": ("automation-schedule", []),
    "automation-project": ("automation-project", []),
    "automation-history": ("automation-history", []),
    "automation-delete": ("automation", ["delete-pipeline"]),
    "settings": ("dashboard", ["account", "account-settings"]),
    "settings-editor": ("icon-settings", []),
    "editor-icons": ("icon-settings", ["bottom"]),
    "integrations-hooks": ("dashboard", ["account", "account-settings", "settings-integrations", "hooks"]),
    "integrations-agents": ("dashboard", ["account", "account-settings", "settings-integrations", "agents"]),
    "integrations-credentials": ("dashboard", ["account", "account-settings", "settings-integrations", "bottom"]),
    "editor-dark-preview": ("icon-settings", ["preview-dark"]),
    "terminal-bindings": ("dashboard", ["account", "account-settings", "settings-terminal", "bottom"]),
    **{f"settings-{key}": ("dashboard", ["account", "account-settings", f"settings-{key}"])
       for key in ("browser", "worktrees", "terminal", "integrations", "voice", "shortcuts", "remote", "system")},
    "activity": ("dashboard", ["account", "account-settings", "settings-activity"]),
    "new-task": ("dashboard", ["new-task"]),
    "task-link": ("task-link", []),
    "task-branch": ("task-branch", []),
    "new-session-models": ("dashboard", ["new-task","agent-chip"]),
    "new-session-stars": ("dashboard", ["new-task","agent-chip","model-star-0","start-tab-starred"]),
    "new-session-claude": ("dashboard", ["new-task","agent-chip","start-tab-claude","model-0"]),
    "new-chat-models": ("dashboard", ["new-task","chat-mode","agent-chip"]),
    "new-chat": ("dashboard", ["new-task", "chat-mode"]),
    "new-project": ("dashboard", ["new-project"]),
    "new-folder": ("dashboard", ["new-project", "new-folder"]),
    "icons": ("dashboard", ["new-project", "project-icon"]),
    "search": ("dashboard", ["search"]),
    "chat": ("workspace", []),
    "terminal": ("workspace", ["Terminal"]),
    "models": ("workspace", ["model-picker"]),
    "history": ("workspace", ["history-tab"]),
    "files-tabs": ("files-tabs", []),
    "web-chooser": ("web-chooser", []),
    "web-tab": ("web-empty", []),
    "web-tabs": ("web-tabs", []),
    "web-favorites": ("web-favorites", []),
    "web-more": ("web-favorites", ["toggle-all-bookmarks"]),
    "files": ("worktree", []),
    "editor": ("worktree", ["QuietHours.swift"]),
    "folder-card": ("folder-card", []),
    "replace-file": ("replace-file", []),
    "dirty-editor": ("dirty-editor", []),
    "commit": ("workspace", ["commit"]),
    "discard": ("discard", []),
}


def capture(binary, size, theme, scale):
    dest = OUT / f"{size}-{theme}-{scale}x"
    dest.mkdir(parents=True, exist_ok=True)
    for name, (scene, clicks) in SCREENS.items():
        if name in ("commit", "history") and int(size.split("x")[0]) < 910:
            clicks = ["show-pane", *clicks]
        script = dest / f"{name}.steps.json"
        steps = [dict(t=(i+1)*0.12, type="move" if k.startswith("hover:") else "click", key=k.removeprefix("hover:")) for i, k in enumerate(clicks)]
        scroll = {"bottom": -4000, "hooks": -700, "agents": -1050}
        if clicks and clicks[-1] == "board-right":
            steps[-1] = dict(t=steps[-1]["t"], type="wheel", x=470, y=270, dx=-1200, dy=0)
        if clicks and clicks[-1] in scroll:
            steps[-1] = dict(t=steps[-1]["t"], type="wheel", x=470, y=270, dy=scroll[clicks[-1]])
        script.write_text(json.dumps(steps))
        args = [binary, "--scene", scene, "--size", size, "--theme", theme,
                "--scale", scale, "--script", script, "--at", "0.8",
                "--tree", dest / f"{name}.json", "--snap", dest / f"{name}.png"]
        result = subprocess.run(args, cwd=ROOT, capture_output=True, text=True)
        if result.returncode:
            sys.exit(f"{name} failed\n{result.stderr}")
        tree = json.loads((dest / f"{name}.json").read_text())
        for warning in tree.get("warnings", []):
            if warning.startswith("unkeyed sibling shift") or "workspace-mode/" in warning:
                sys.exit(f"{name} at {size} failed layout checks. {warning}")
        width = tree["viewport"][0]
        scroll_control = {"settings-voice-bottom": "settings-voice-speaker", "new-session-stars":"model-star-0","new-session-models":"model-0","new-session-claude":"start-effort","new-chat-models":"model-0","model-switcher":"model-switcher", "terminal-models":"model-effort-1", "shortcut-presets":"preset-effort-codex-1", "git-client":"git-save", "settings-notifications":"settings-activity-notify",
                          "integrations-credentials": "settings-revert",
                          "integrations-hooks": "hook-toggle-claude",
                          "integrations-agents": "settings-codex-yolo",
                          "editor-icons": "settings-file-icon-install",
                          "terminal-bindings": "settings-terminal-keybind-add"}.get(name)
        if scroll_control and not any(node.get("key") == scroll_control
                and 0 < node["rect"][1] <= tree["viewport"][1] - node["rect"][3]
                for node in tree["elements"]):
            sys.exit(f"{name} at {size} cannot reach {scroll_control}")
        panel = {"pane-question":"pane-request","pane-approval":"pane-request","pane-chat":"pane-composer", "pane-thread":"pane-transcript", "cli-text":"cli-menu", "cli-search":"cli-choices", "pane-terminal":"pane-shell-1","cli-picker":"cli-choices","project-removal": "project-sessions", "attachments": "attached-images", "documents": "unsaved", "paired-remove": "peer-plan",
                 "voice-result": "voice-result", "build-output": "build-output"}.get(name)
        if panel and not any(node.get("key") == panel and node["rect"][3] >= 40
                             for node in tree["elements"]):
            sys.exit(f"{name} at {size} hides the content of {panel}")
        if name.startswith("sprint"):
            # SwiftUI keeps a 280 pt strip per column. Deliberately scroll
            # the same viewport to verify its two edges at both sizes.
            elements = {n.get("key"): n["rect"] for n in tree["elements"]}
            x, y, w, h = elements["sprint-Atlas"]
            column = 2 if name == "sprint-end" else 0
            left, top, width_col, height_col = elements[f"sprint-Atlas-{column}"]
            if not (x <= left and left + width_col <= x + w + 0.5 and width_col == 260 and height_col >= 100):
                sys.exit(f"{name} at {size} cannot reach column {column}")
        for node in tree["elements"]:
            if name.startswith("sprint") and "/sprint-Atlas/" in node["path"]:
                # Offscreen cards are clipped by the horizontal scroll view.
                continue
            if node.get("role") in {"button", "dialog", "textbox"}:
                x, _, w, _ = node["rect"]
                if x < -0.5 or x + w > width + 0.5:
                    sys.exit(f"{name} at {size} clips {node['path']} horizontally")
    print(dest, flush=True)
    return dest.name


if __name__ == "__main__":
    subprocess.run(["cargo", "build", "--locked"], check=True, cwd=ROOT)
    binary = ROOT / "target" / "debug" / ("cascade-rune.exe" if sys.platform == "win32" else "cascade-rune")
    light = capture(binary, "1000x680", "light", "2")
    dark = capture(binary, "760x480", "dark", "1")
    with (OUT / "README.md").open("w", encoding="utf-8") as gallery:
        print("# Cascade Rune fixture gallery\n", file=gallery)
        print("Screen | 1000 × 680 light, 2× | 760 × 480 dark, 1×", file=gallery)
        print("--- | --- | ---", file=gallery)
        for name in SCREENS:
            label = name.replace("-", " ").title()
            print(f"{label} | ![{label}]({light}/{name}.png) | ![{label}]({dark}/{name}.png)", file=gallery)
