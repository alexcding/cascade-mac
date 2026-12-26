# Cascade for iOS

[Install Cascade for iPhone or iPad via TestFlight](https://testflight.apple.com/join/439fh7Tj).
You can also open this link from the account menu at the bottom left of the Mac sidebar.

Open [Cascade.xcodeproj](Cascade.xcodeproj) in Xcode 27 on Apple Silicon, select **Cascade**, and run on an iPhone or iPad simulator (iOS 26+). The checked-in `project.xcproj` is Xcode's native JSON project. Its source folders are synchronized. No project generator is required.

Install Rust 1.88+ with rustup. The build phase installs the selected ARM64 iOS target if missing, then builds the locked Rust static library in `.build/rust`. A second phase builds the chat view shared with the Mac ([cascade-chat-view](../crates/cascade-chat-view/SOURCES.md)) in `.build/chat-view`. It needs a newer Rust, which rustup installs beside yours, and takes several minutes the first time. The iOS target defaults to the maintainer's team with CloudKit enabled for [Connect from anywhere](../docs/remote/08-anywhere.md) and notifications. For a LAN-only build on another team, set `CASCADE_ICLOUD` to `NO` and choose a signing team and bundle identifier you can provision.

## Connect

1. On the same network, open Cascade on the Mac and choose **Settings → Remote → Allow other Macs to connect → Show Code**.
2. Tap **Pair a Mac → Scan QR Code** and point the camera at the code on the Mac. Without a camera, allow local network access, select the nearby Mac or enter its displayed `host:port`, then enter the six digits.
3. In **Tasks**, tap the two lines at the top left or swipe in from the left edge. Each paired Mac has its own projects, tasks and read-only **Chats** folder. Search by Mac, project, task name, branch or agent. Tap a task to switch directly to that Mac. Each is one line: its name and, at the end, the same indicators as the Mac, or how long ago it was active when there is none. **Settings → Show message previews** adds a second line with the latest message. An arc in the agent’s color means work is in progress, yellow means input is needed, and green marks an unread reply. Cascade remembers unread replies separately for each Mac and conversation across launches. The dot clears once the conversation loads in the foreground.
4. Select a task to read its conversation. Pinch the transcript to resize text within the screen width. This updates the text size in Settings. With the updated Mac app, you can send a follow-up while Codex works, even when the input placeholder is hidden. If the Mac reports a question or menu, tap **Open Terminal** to check it. Your chat draft stays in Chat. Type `/` for agent commands or `@` for files from this worktree. Choosing a suggestion only edits the draft. Wait until the agent is idle to send a slash command.
5. Tap **•••** to open the actions sheet. It groups message tools, task actions and project creation. The **+** beside the message field also opens the writing tools. Choose **Terminal** in the sheet for direct input, including approval prompts. The keyboard button shows shortcuts. Return sends one line. Switch back to Chat from the same sheet. Shell-only tasks open directly in Terminal.
6. Choose **••• → Tabs** for the task’s [open tabs](../docs/remote/07-browser.md). The Mac renders the tab at your pane size. Web tabs use the Mac’s sign-in and support taps and scrolling. Other tabs are view only. Pair only devices you trust with these accounts. Video uses less data automatically on cellular. Away from your LAN, Cascade connects as described in [Connect from anywhere](../docs/remote/08-anywhere.md) when both apps are signed for iCloud. To use the Mac of someone with another Apple Account, open the invitation link they send from **Settings → Remote → Invite someone**; they allow your device on the Mac. Otherwise pair using a reachable private VPN address and port.
7. Settings is the gear at the top of the sidebar. Use **Settings → Devices → Edit** to drag paired Macs into sidebar order. The order is saved on this device and the open task stays in place. Tap a task in the sidebar to switch Macs. In Devices you can also pair another Mac or swipe to forget one locally. Use **Remove** on the Mac to revoke the device. On launch Cascade reconnects to the last selected Mac. If that Mac changes address or port, Cascade looks for it on Bonjour and verifies the existing pairing before saving the new address. Settings also controls chat text size (default 20), terminal wrapping and message previews.

Each Mac controls the order, grouping and filters in its section of the mobile sidebar. Drag or sort tasks on that Mac to change their order. For older Macs, Cascade keeps the order received within each folder.

To switch agents, long-press a task or tap **•••**, then choose **Continue in Claude** or **Continue in Codex**. Confirm the switch once the agent has finished and any questions are answered. The updated Mac app starts the other agent in the same worktree with your uncommitted changes and a recap. Switching back resumes that agent’s conversation with an update on what it missed. Shell-only tasks and standalone chats have no handoff action.

The **+** beside a Mac starts a task or adds an existing folder on that Mac as a project. Long-press a task or use **•••** to start, fork, rename or remove it. Check the list of affected tasks and whether the worktree will be deleted before confirming removal. The host checks the list again before proceeding.

For multiple phones or tablets, choose **Show Code** again on the Mac for each device. Each pairing has its own token. Devices can connect concurrently, and removing one leaves the others connected. Viewers share the same shell. With the updated Mac and iOS apps, a chat or terminal line reserves input through Return. The Mac rejects overlapping keystrokes and displays a warning while keeping the terminal connected. A reservation expires five seconds after the paste if Return never arrives. If delivery is interrupted, check the terminal before choosing **Dismiss** or **Restore Draft**. Restoring a draft never submits it.

Chat draws the conversation with the view shared with the Mac, from rows made by Synara’s own code. With VoiceOver on, or for a chat that code cannot read, it shows the Mac’s bundled Synara page instead. Attachments show by name, and text is copied a message or a code block at a time. The bars at the left mark your messages: slide a finger along them to move through the chat. Terminal displays the current screen as plain text. Wrapping changes only the phone’s display. The Mac keeps control of the PTY dimensions. Use the matching Mac build for agent chat input and completions. Older Mac versions without launch identity still support direct Terminal input. Writing to standalone chats, CloudKit sharing and direct Simulator control are [planned](../docs/remote/06-ios.md).

## Dictation and shared drafts

Open a live session and tap the microphone in Chat or Terminal. The first tap asks for
microphone access. Speak while the waveform is active. Correct words directly in the
field. The square stops and keeps the draft. The arrow stops and sends it after
transcription, including Return for a terminal line. **Cancel** discards the recording.
A take lasts up to two minutes. Switching sessions or leaving the app cancels capture.

The phone compresses audio to 24 kbps AAC-LC (16 kHz mono) before sending it one way
over the paired connection to the Mac. The Mac previews the words using its installed
speech language and sends the same AAC in an M4A file to GPT-6.3 Astra
through Codex for the final transcript. Use the current Mac app with its default embedded
backend and a Codex CLI signed in with access to that model. If transcription fails,
review the available preview and send it manually.

Chat shares its draft with the Mac. Update both apps to use writing tools,
suggestions and Send. The Mac prepares the edits and suggestions. Send syncs
the last edit and asks the Mac’s chat composer to submit it. If the Mac draft changed, review
both drafts before sending. Terminal starts private. To share one terminal
line, tap **Share draft** with an empty field and confirm. Other paired devices can
then see and edit the line before Return. Never enable sharing for passwords or
other secrets. Sharing switches off after sending, leaving the terminal or putting
the app in the background. Private input still goes to the PTY on Return, and
other viewers see whatever the terminal echoes. Dictation always sends audio
and its preview to the paired Mac.

Dictation checks the shared draft before Send. A changed draft or ambiguous
correction waits for review. For Terminal, the Mac also verifies the foreground
process and checks for prompts before pasting and again before Return. If delivery
is interrupted, check the terminal before submitting the retained draft.
Standalone chats on iOS remain read-only.

## Code

- `App` owns the root, `AppCoordinator` owns whether Settings is open, Mac selection and pairing presentation. `SessionCoordinator` keeps chat and terminal drafts separate while switching tasks on that Mac.
- `AppContainer` injects the remote client, Keychain store, discovery service and terminal factory. Each terminal attachment has its own lifetime.
- `Scenes` contains SwiftUI views and main-actor `@Observable` view models. `Services` contains domain types and adapters.
- `Scenes/Chat` holds the chat view: `GPUIChat` loads the framework when a chat is first shown, `ChatRowsView` puts it in a system scroll view, and `Services/ChatRows` makes its rows with `TranscriptRows.js`. Run a Debug build with `CASCADE_CHAT_DEMO` naming a file with a thread snapshot to see the app without a Mac.
- `Transport` links the shared Rust Remote client without linking the Mac server. It shares one runtime and reuses pinned connections for reads. Change notifications refresh visible data, with periodic checks for missed updates. The terminal pushes frames to Swift only when needed. The Swift adapter frees each response and closes streams when the view disappears.

## Verification

```sh
xcodebuild -project ios/Cascade.xcodeproj -scheme Cascade \
  -destination 'platform=iOS Simulator,name=iPhone 18 Pro' \
  -derivedDataPath ios/.build/xcode test
cargo test --locked --manifest-path ios/Transport/Cargo.toml
cargo test --manifest-path crates/cascade-backend/Cargo.toml --lib remote::
cargo test --manifest-path crates/cascade-ptyd/Cargo.toml --lib
```

## Continuous integration

Run `bash ios/scripts/ci.sh` on an Apple Silicon Mac with Xcode 27 and rustup.
Set `IOS_SIMULATOR_ID` to choose a particular device. Otherwise the script uses an
available iPhone simulator. Without an iPhone runtime it builds the Swift tests
and prints a warning that they did not run. The Rust tests always run.

The build archives the iOS Release scheme without distribution signing and checks
the executable, platform and bundle ID (`com.alexcding.cascades`). The local output
is `ios/.build/ci/Cascade.xcarchive`.

On main, changes to the iOS app, shared Rust client, shared browser and sidebar sources, icon, bundled chat assets or iOS workflow request
**Build iOS** on the private Mac runner. The public dispatch status confirms that the
build was requested. The build and test results are in the private workflow.
Push builds only test and archive. The private workflow offers a manual TestFlight upload for a trusted source branch. The separate release workflow tests and archives iOS at the same commit as the Mac app. For a published release, it uploads to TestFlight after the Mac assets are published. A draft run skips the upload. Signing stays in the private pipeline. These workflows do not submit the app for App Store review.

The app's `Info.plist` declares `ITSAppUsesNonExemptEncryption` as Boolean false, matching the declaration recorded for version 1.0 build 2. The connection still uses TLS and authenticated pairing. CI checks the archived value. Reassess the [Apple documentation requirements](https://developer.apple.com/help/app-store-connect/reference/app-information/export-compliance-documentation-for-encryption) if encryption or distribution territories change.
