# Cascade for iOS

[Install Cascade for iPhone or iPad via TestFlight](https://testflight.apple.com/join/439fh7Tj).
You can also open this link from the account menu at the bottom left of the Mac sidebar.

Open [Cascade.xcodeproj](Cascade.xcodeproj) in Xcode 27 on Apple Silicon, select **Cascade**, and run on an iPhone or iPad simulator (iOS 26+). The checked-in `project.xcproj` is Xcode's native JSON project. Its source folders are synchronized. No project generator is required.

Install Rust 1.88+ with rustup. The build phase installs the selected ARM64 iOS target if missing, then builds the locked Rust static library in `.build/rust`. A second phase builds the chat view shared with the Mac ([cascade-chat-view](../crates/cascade-chat-view/SOURCES.md)) in `.build/chat-view`. It needs a newer Rust, which rustup installs beside yours, and takes several minutes the first time; after that the same source takes the one kept on this Mac (`library.sh` there). The iOS target defaults to the maintainer's team with CloudKit enabled for [Connect from anywhere](../docs/remote/08-anywhere.md) and notifications. For a LAN-only build on another team, set `CASCADE_ICLOUD` to `NO` and choose a signing team and bundle identifier you can provision.

## Connect

1. On the same network, open Cascade on the Mac and choose **Settings → Remote → Allow other Macs to connect → Show Code**.
2. Tap **Pair a Mac → Scan QR Code** and point the camera at the code on the Mac. Without a camera, allow local network access, select the nearby Mac or enter its displayed `host:port`, then enter the six digits.
3. On an iPhone, or in a compact window, **Tasks** is a screen of its own: tap a task to open its chat, and tap Back or swipe in from the left edge to return. If the Mac you were using stops answering, its tasks stay listed there so you can go back to the open chat. In a regular-width portrait window the list slides over the left side of the chat. Open it with the sidebar button or a swipe in from the left edge, and tap outside it or swipe it away to dismiss it. In a regular-width landscape window the list stays beside the chat as you switch tasks. Use the sidebar button to hide it or bring it back. Each paired Mac has its own projects, tasks and read-only **Chats** folder, under its name and a picture of the Mac it is; one with an older Cascade has a plain desktop Mac. **New**, search and Settings are at the bottom. Search by Mac, project, task name, branch or agent. Tap a task to switch directly to that Mac. Each is one line: its name and, at the end, the same indicators as the Mac, or how long ago it was active when there is none. **Settings → Show message previews** adds a second line with the latest message. An arc in the agent’s color means work is in progress, yellow means input is needed, and green marks an unread reply. Cascade remembers unread replies separately for each Mac and conversation across launches. The dot clears once the conversation loads in the foreground.
4. Select a task to read its conversation. Pinch the transcript to resize text within the screen width. This updates the text size in Settings. With the updated Mac app, you can send a follow-up while Codex works, even when the input placeholder is hidden. If the agent asks something, a card takes the message box’s place: allow or decline a tool or a plan, or answer its questions. Your draft stays. What is too long to show whole, a rule kept for later sessions and a list a command opens are for the Mac, and a note says so when it waits there. This needs a Mac with this version of Cascade. While the agent works and nothing is written, the square beside the microphone stops it, as Stop on the Mac does. A Mac with an older Cascade doesn’t offer it. Type `/` for agent commands or `@` for files from this worktree. Choosing a suggestion only edits the draft. The **+** has Camera, Photos and Files first, then commands and skills: up to ten files, 25 MB each, go with a message, with words or without. Each goes to the Mac as it is picked; tap one that failed to try again. They need a Mac with this version of Cascade. To put the keyboard away, swipe down anywhere on the message box, drag the chat down onto the keyboard or tap the chat. Scrolling alone leaves it up. A slash command sent while the agent works waits in the agent’s own queue.
5. Tap **•••** to open the actions sheet. It groups message tools, task actions and project creation. The **+** beside the message field also opens the writing tools. There is no terminal on the phone: menus and shell-only tasks are for the Mac.
6. Tap the tabs button before **•••**, shown while the task has tabs, for Chat and its [open tabs](../docs/remote/07-browser.md), kept as they are on the Mac. A tab takes the chat’s place, and the same menu goes back. The Mac renders the tab at your pane size. Web tabs use the Mac’s sign-in and support taps, scrolling, and pinch to zoom. When the Mac has a device open in Simulator, tap or swipe with one finger to control it from the Simulator tab. Other tabs are view only. Pair only devices you trust with these accounts. Video uses less data automatically on cellular. Away from your LAN, Cascade connects as described in [Connect from anywhere](../docs/remote/08-anywhere.md) when both apps are signed for iCloud. To use the Mac of someone with another Apple Account, open the invitation link they send from **Settings → Remote → Invite someone**; they allow your device on the Mac. Otherwise pair using a reachable private VPN address and port.
7. Settings is the gear at the bottom right of the sidebar. Use **Settings → Devices → Edit** to drag paired Macs into sidebar order. The order is saved on this device and the open task stays in place. Tap a task in the sidebar to switch Macs. In Devices you can also pair another Mac or swipe to forget one locally. Use **Remove** on the Mac to revoke the device. On launch Cascade reconnects to the last selected Mac and opens the task shown last, one for all the Macs. If that Mac changes address or port, Cascade looks for it on Bonjour and verifies the existing pairing before saving the new address. Settings also controls chat text size (default 17) and message previews, and its **AI Usage** shows what each agent’s plan has used on each paired Mac, with when it resets. Over a chat, the ring after the task’s name shows how full the agent’s conversation is; tap the name for its model, context and plan usage. The model button beside the message box only picks the model and effort.

The sidebar lists the Macs that are connected; the others are in **Settings → Devices**. Each Mac controls the order, grouping and filters in its section of the mobile sidebar. Drag or sort tasks on that Mac to change their order. For older Macs, Cascade keeps the order received within each folder.

To switch agents, long-press a task or tap **•••**, then choose **Continue in Claude** or **Continue in Codex**. Confirm the switch once the agent has finished and any questions are answered. The updated Mac app starts the other agent in the same worktree with your uncommitted changes and a recap. Switching back resumes that agent’s conversation with an update on what it missed. Shell-only tasks and standalone chats have no handoff action.

The **+** beside a Mac starts a task or adds an existing folder on that Mac as a project. Long-press a task or use **•••** to fork, rename or remove it. Check the list of affected tasks and whether the worktree will be deleted before confirming removal. The host checks the list again before proceeding.

For multiple phones or tablets, choose **Show Code** again on the Mac for each device. Each pairing has its own token. Devices can connect concurrently, and removing one leaves the others connected. A message reserves the agent’s input on the Mac until it is sent, so two devices never type into each other.

Chat draws the conversation with the view shared with the Mac, with an agent’s work laid out as Alma does. One it cannot draw says so, with Try Again. Attachments show by name, and text is copied a message or a code block at a time, or selected: hold a word, then drag the ends. The bars at the left mark your messages: slide a finger along them to move through the chat. A conversation opens at its latest messages, and the earlier ones are laid out over them as you read; the last eight you looked at open at once. What you send shows at once, before the Mac has it. Use the matching Mac build for agent chat input and completions.

## Dictation and shared drafts

Open a live session and tap the microphone at the right of the message box. Send stands
beside it once something is written. The first tap asks for microphone access. While it
listens the words show in grey a few seconds after each pause, over a cross, your voice as a moving
wave, a square and an arrow. They go in where the cursor was, and the rest of the draft
waits. A keyboard that is up stays up, without its suggestions, and the words can be
corrected with it as you speak. The
square stops and keeps the draft. The arrow stops and sends it after transcription, also
when pressed while the last words are being written.
**Cancel**, in the place of **+**, takes the words back. Phrases already spoken have been sent to Codex by then.
It listens until you stop it, pauses included, for up to an hour, and keeps the screen on meanwhile. Leaving
the app or a phone call ends it and keeps the words written so far. Switching sessions discards them.

The phone compresses audio to 24 kbps AAC-LC (16 kHz mono) before sending it one way
over the paired connection to the Mac. The Mac sends each phrase, as you pause,
to GPT-6.3 Astra through Codex, so when you stop only the last phrase is waited for.
You can mix languages. Use the current Mac app with its default embedded
backend and a Codex CLI signed in with access to that model. If transcription fails,
review the available preview and send it manually.

Chat shares its draft with the Mac. Update both apps to use writing tools,
suggestions and Send. The Mac prepares the edits and suggestions. What you type on either shows on the
other as you type, and edits in different places are both kept. If both changed the same words, choose
which draft to keep, or send yours and the Mac’s stays there. A message sent as the network drops is
tried for half a minute and typed once, and a recording goes on through a short loss. Dictation always sends audio and its preview to the
paired Mac.

Dictation checks the shared draft before Send. A changed draft or ambiguous
correction waits for review.
Standalone chats on iOS remain read-only.

## Code

- `App` owns the root, `AppCoordinator` owns whether Settings is open, Mac selection and pairing presentation. `SessionCoordinator` keeps each task’s draft while switching tasks on that Mac.
- `AppContainer` builds every view model and passes its services to its initializer (the remote client, Keychain store, discovery service and microphone), as the Mac app's `Container` does. A view model never builds another, a view never reaches a service, and tests build the container with stand-ins.
- `SessionCoordinator` owns the message box of a task's run: `ComposerViewModel` syncs the draft with the Mac, dictates and suggests; `ConversationViewModel` keeps the draft and sends it. `MessageComposer` only draws it. A `DraftFile` reads what was picked and takes it to the Mac in pieces. `AgentControls` after the **+** keeps the agent's model, context and plan usage as the Mac has them, read while the box is on screen (`GET /api/session-agent`), and switches the model through the Mac (`switch-model`), which types it to an idle agent only. Stop is the `interrupt` command: the Mac app presses Escape in a turn alone, never over a question.
- `Scenes` contains SwiftUI views and main-actor `@Observable` view models. `Services` contains domain types and adapters.
- `SessionsView` shows the list and the chat in one `UISplitViewController` at every width (`SessionColumns`), with `SessionSidebar` as the list. At regular width the window’s aspect ratio decides whether the list slides over the chat or sits beside it. At compact width the system stacks them, the chat pushed over the list. Nothing may paint behind the list, as the column's own material shows there. The same two columns are kept as the window changes shape, since making them anew ends dictation. On an iPhone, going back to the list stops dictation and keeps its last words in the draft (`ComposerViewModel.covered`). `SessionDirectory.sidebar` says whether the list is shown, and what the person does to the columns is told back to it. A task picked in a list that slides over the chat loads under it, and the list goes once the new chat is drawn (`SessionDirectory.arrived`), or after 0.35 seconds with a page that loads. A stacked list pushes the chat at once.
- `Scenes/Chat` holds the chat view: `RuneChat` loads the framework when a chat is first shown, `ChatRowsView` puts it in a system scroll view, and `macos/Services/Chat/ChatRowsBridge.swift` passes snapshots to Rust to build rows off the main thread. Run a Debug build with `CASCADE_CHAT_DEMO` naming a file with a thread snapshot to see the app without a Mac. `CASCADE_CHAT_DEMO=mix` shows every kind of Markdown, small and big, in one chat (`App/ChatPages`), which the tests time as they scroll through it. With `CASCADE_CHAT_SCROLL=<seconds>` it scrolls by itself and prints its times, for a real iPhone. A chat opens with its last screens laid out alone, and older messages are laid out as the reader comes near them. A task's conversation, and a chat, is read from the Mac the same way, by the rule the Mac app reads it by (`ChatPart`): its last two messages from the person with what came of them, or as many as make about two of the Mac's windows, then ten more at a time (`ConversationViewModel.loadOlder`), with a wheel over the first while they come.
- `Transport` links the shared Rust Remote client without linking the Mac server. It shares one runtime and reuses pinned connections for reads. Change notifications refresh visible data, with periodic checks for missed updates. The Swift adapter frees each response and closes streams when the view disappears.

## Verification

```sh
xcodebuild -project ios/Cascade.xcodeproj -scheme Cascade \
  -destination 'platform=iOS Simulator,name=iPhone 18 Pro' \
  -derivedDataPath ios/.build/xcode test
cargo test --locked --manifest-path ios/Transport/Cargo.toml
cargo test --manifest-path crates/cascade-backend/Cargo.toml --lib remote::
python3 crates/opencode-terminal/smoke.py macos/.build/opencode/cascade-ptyd
```

## Continuous integration

Run `bash ios/scripts/ci.sh` on an Apple Silicon Mac with Xcode 27 and rustup.
It runs no tests; run those in Xcode or with the commands above before you push.

The build archives the iOS Release scheme without distribution signing and checks
the executable, platform and bundle ID (`com.alexcding.cascades`). The local output
is `ios/.build/ci/Cascade.xcarchive`.

No push starts a build. **Build iOS** is started by hand on the private Mac runner, and only archives by default. The private workflow offers a manual TestFlight upload for a trusted source branch. The separate release workflow archives iOS at the same commit as the Mac app. It uploads to TestFlight after the Mac assets are published. Signing stays in the private pipeline. These workflows do not submit the app for App Store review.

The app's `Info.plist` declares `ITSAppUsesNonExemptEncryption` as Boolean false, matching the declaration recorded for version 1.0 build 2. The connection still uses TLS and authenticated pairing. CI checks the archived value. Reassess the [Apple documentation requirements](https://developer.apple.com/help/app-store-connect/reference/app-information/export-compliance-documentation-for-encryption) if encryption or distribution territories change.
