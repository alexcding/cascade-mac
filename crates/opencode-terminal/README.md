# Cascade's OpenCode terminal

The Mac uses the [OpenCode desktop terminal and process daemon](https://github.com/anomalyco/opencode/tree/51b58b1b9828d77213ecf8837f617f4088db282b/packages).
The Xcode scheme runs `build.sh`. For a standalone check from the repository root, run

```sh
crates/opencode-terminal/build.sh
python3 crates/opencode-terminal/smoke.py macos/.build/opencode/cascade-ptyd
python3 crates/opencode-terminal/regression.py macos/.build/opencode/cascade-ptyd
```

Add `--idle` to the regression command to check that a detached shell stays alive and the helper exits 30 seconds after the last shell and client leave.

The build stages a sparse checkout in `macos/.build/opencode`. The initial build needs network access for Git, Cargo, rustup and Zig. The two OpenCode components pin their own headless Ghostty VT dependencies. Cascade has no Ghostty XCFramework or separately built VT engine. What a fresh clone builds is kept in `~/Library/Caches/com.alexcding.cascade.build/terminal` under a fingerprint of this folder, and a checkout with no clone of its own takes it from there.

The default font is the Mac's own SF Mono (OpenCode's "system" choice, `TERM_FONT`), so no font is bundled. Box drawing and the Powerline separators are drawn by OpenCode, not by a font. `png` in `View.toml` is what draws Apple's colour emoji.

## One library in a Release app

A Debug app has two Rune libraries, the terminal's and the chat view's, since each links in seconds. A Release app has one:
`build.sh <Contents> Release` builds this package with its `chat` feature, which takes in `crates/cascade-chat-view/mac/lib.rs`, under the
`ship` profile, into `macos/.build/opencode/ship`. Rune is then in the app once. `libCascadeChatView.dylib` is a link to
`libcascade_terminal.dylib` there, so the app loads the chat view's functions by the same name in both. The first link takes about five minutes.

OpenCode's own translations, themes and sounds are left out of both (`OPENCODE_RUNE_BUNDLE_ASSETS`): Cascade shows none of them.

## Ownership

- `view.rs` embeds OpenCode's terminal surface using Rune's Metal backend. AppKit supplies the Metal layer, text input, geometry and clipboard. A hidden tab keeps its stream worker. One renderer and drawable pool can be reused across tab switches. Simultaneously visible panes use separate renderers.
- `bridge.rs` is a binary target in OpenCode's process daemon. It adapts the existing Unix socket protocol, process identity, session pairing and input reservations to `opencode_pty::TerminalService`. The helper keeps the filename `cascade-ptyd` for launch and packaging. It runs independently of the OpenCode CLI and server.
- The service owns PTYs, terminal query replies and checkpoints. The desktop worker receives checkpoint bytes, replay from the checkpoint offset, then output and resizes. Only encoded user input returns from the desktop worker. The wire revision is `opencode-pty-9-vt`. Both Macs need compatible revisions for a paired terminal. Older binary snapshots cannot be imported.
- Closing the window keeps the process running. The detached helper keeps shells alive through a self-relaunch or unexpected app exit. Quit and update restart stop them. A transport reconnect can restore a shell while the helper is alive. Unacknowledged input is never replayed.
- Ordinary input waits for the PTY writer before the adapter acknowledges it. A shell accepts one outstanding write of at most 1 MiB. The Mac sends chunks of up to 64 KiB.
- Local and paired chat both pin the foreground process group for the whole message. For a reserved paste and its Return or Tab, the adapter checks that group on the PTY writer and waits up to two seconds per part for the terminal to accept the bytes. Competing keystrokes get an immediate busy response. A timeout or process change stops the write and cancels the reservation. The kernel may still deliver an accepted prefix.
- After the last output and exit event, one shared receiver releases finished terminals even if no viewer is attached. Quit waits for OpenCode to stop the remaining shells concurrently.

## Upgrading

Update the commit in `build.sh` and match the Rune dependency in `View.toml` to the upstream desktop workspace. Rebase the local patches in build order.

- `host.patch` exposes encoded input, resize and a worker fence, leaves stream sizing to the socket owner, exposes font weight and reads the PTY foreground group.
- `appearance.patch` aligns the insets and block cursor with Cascade, exposes the upstream wheel handler and draws Powerline's branch symbol, which SF Mono has not.
- `input.patch` lets the adapter run a submission on OpenCode's existing writer and read cached lifecycle state without waiting for foreground queries.
- `lifecycle.patch` adds an exit notification for the adapter and exposes OpenCode's parallel shutdown method.
- `colors.patch` gives the service the view's palette before the first query and on theme changes. Only programs that enable mode 2031 receive unsolicited scheme reports.

`View.toml` and `crates/cascade-chat-view` name the same Rune commit: move them together, or a Release app carries two.

Regenerate `View.lock` from the staged manifest, also after the chat view's own dependencies change, and check the service's Zig pin. Verify both Python checks, CascadeTests and packaged licenses together. The build uses the upstream process daemon's lockfile.
