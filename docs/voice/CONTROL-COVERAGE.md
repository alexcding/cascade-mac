# Cascade voice and remote controls

Use **Live Voice Control** for conversation and actions on the same WebRTC call, or use
ordinary **Voice Control** to send speech one phrase at a time. The separate
**Talk to Codex** call has no view of Cascade and cannot operate it.

## Where control stops

| Area | What works | What still needs the mouse or keyboard |
| --- | --- | --- |
| Lists, pages and panes | Press a visible row, tab, button or link. Find in Page is available on supported pages. | No general scroll, hover, drag, drop, resize, reorder or multi-select action. A hidden item may require manual navigation first. |
| Writing and editing | Dictate at the caret, ask for a draft, revise it aloud, then ask to insert it. Targeting a field by ID can replace its contents. | No general selection by range, cursor motion, undo, arbitrary shortcuts or clipboard commands. Check the destination before asking to type. |
| Sidebar and Settings | Switch sessions, open Settings by voice, press exposed controls and choose a listed row menu item. | No general menu bar traversal, native slider adjustment or reliable access to custom controls without a label or accessible role. |
| Terminal and chat | Read exposed items, request a picture of a visible terminal or chat, click a target, type and submit. | No arbitrary terminal control keys or terminal scrollback navigation. Terminal line breaks become spaces. Shell password prompts cannot reliably be detected. |
| Diff, review and browser pages | Operate exposed web controls and links in view. | No coordinate clicks on general pages, inspection of arbitrary canvas content, or traversal into nested frames or shadow trees. |
| Simulator | Open the session's Simulator tool when offered. Operate exposed panel buttons. | No voice action for tapping or swiping inside the device stream. |
| Windows and screen questions | Work with Cascade's visible titled windows. Live Voice Control selects the display under the pointer or opens the macOS picker for screen questions. | Desktop sharing is read-only. The tray, update check and Voice Control toggle are excluded from the command list. |
| Other Mac apps | With **Control other apps** and macOS Accessibility permission, use Live Voice Control to switch to a running app, click by label or under the pointer, focus a field, type one line, scroll or use [supported keys](README.md#controlling-other-mac-apps). Try “Mouse, click here” or “Keyboard, press Tab”. | Targets the front app, regardless of screen sharing. Naming an app in a click requires it to be in front. No raw coordinate clicks, arbitrary keystrokes, secure fields or system permission dialogs. Controls must expose supported Accessibility attributes. |

The most useful additions would be scrolling a named pane, finding and revealing an item
offscreen, then selecting and editing part of a draft. Today a look shares a budget of 300
native and web elements across windows, with native controls first. Terminal items are collected
separately for spoken requests. Reinspect after the UI changes.

## What requires a person

Background tasks and `cascade-control` use a smaller command list than direct speech. They
cannot use terminal clicks, pictures, dictation, context menus, guarded dialog buttons, or
the dedicated Run, Close and Settings commands. Approval prompts and pull request changes
have additional checks. A spoken sequence that opens a destructive confirmation can stop
and ask for a new phrase. These checks do not make unattended control read-only. It can still
type and submit text in eligible fields and terminals.

## How this was checked

- Read the Debug window with `cascade-control look --json`. The initial view exposed seven
  buttons and four rows, with no active session. A scroll request returned an unknown action.
  The Settings command was listed but refused for automation. The command list now uses
  the same permission list as execution. After relaunch, the Debug view exposed 25 elements
  including Dashboard, Pull Requests, Automation and Settings. The program's command list
  contained just the five permitted commands available on that screen.
- Used Codex with a simulated screen for conversation, drafting, inserting without Return,
  and explaining versus opening Settings. Tested menu selection and terminal input in isolated
  app tests. No live project, permission or review was changed for the audit.
- Checked other surfaces against `VoiceCommand.swift`, `AppViewModel+Voice.swift`,
  `AppControl.swift`, `WebControl.swift`, `VoiceTerminals.swift` and `VoiceGuard.swift`.
  The table describes available actions. Individual controls can vary by page and app state.

To inspect this worktree's Debug build from the repository root, explicitly select its port.

```sh
CASCADE_PORT_FILE="$PWD/macos/.build/dev-data/.server-port" \
  bash macos/Resources/AppControl/cascade-control look --json
```
