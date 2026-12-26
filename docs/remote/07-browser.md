# Remote task tabs

Open **Tabs** in a paired Mac’s task toolbar, or the tabs button before **•••** in a task on iPhone or iPad. It is there while the task has a tab to show (`hasTabs` in the session states); for an older Mac, which does not say, use **••• → Tabs**. Both ends need an updated build. The receiver starts on the active tab when possible. Use the title menu to switch between open web pages, files, file trees, diffs, chats, running terminal tabs and Simulator panels. Empty start pages are omitted.

Web pages accept taps, clicks and vertical scrolling. Other tabs are **View only** on the receiver. They show the Mac’s rendered content, including unsaved edits. The connection offers no download of the underlying file. Audio, text entry in web pages, and native dialogs are outside this implementation. Scrolling inside cross-origin frames can be limited.

Pair only devices you trust to see and interact with signed-in pages. Pairing grants this access automatically. For example, open a private Claude Artifact in **Cascade on the host Mac**. The phone sees that tab using the Mac’s Claude session, even if the phone uses a different Claude account. A login in a separate browser or the Claude desktop app doesn't sign Cascade in. A saved tab whose web view no longer exists reloads with Cascade’s website data and may need a fresh login.

## Why the Mac renders the page

[VS Code port forwarding](https://code.visualstudio.com/docs/remote/ssh#_forwarding-a-port-creating-ssh-tunnel) lets a local browser reach a remote server. That works for development servers, but the receiving browser still has its own cookies and running document. [Claude Code Remote Control](https://code.claude.com/docs/en/remote-control) keeps work on the original machine. [Browserbase Live View](https://docs.browserbase.com/platform/browser/observability/observability) lets viewers interact with an already running browser session. Cascade keeps that session on the paired Mac. Transferring [WebKit’s interaction state](https://developer.apple.com/documentation/webkit/wkwebview/interactionstate) would still require a second browser instance.

## One viewport per task

A live WKWebView has one size. As with [Playwright’s viewport resize](https://playwright.dev/docs/api/class-page#page-set-viewport-size), changing that size lets responsive content reflow. The Mac keeps its browser identity, so desktop-only sites may still show desktop layouts.

- The receiver’s available pane sets the streamed tab’s layout in points. Rotating the phone or resizing the receiving window updates that size.
- On the host Mac you can keep using the same tab. If it is larger than your local pane, scroll around it. Resizing the local window leaves the stream’s layout alone. When no pane shows it, the Mac hosts the surface in a window of its own that is on screen but clear, behind everything and deaf to the mouse: in a window that is not on screen, WebKit runs a page’s timers once a second and its animation frames never.
- One paired device at a time can use a task’s panel. Switching tabs from the receiver releases the previous tab. Closing Tabs sends a release for that viewing session. **End Remote View** on the Mac releases it immediately. If a device disconnects without sending a close, the Mac restores the local layout after 30 seconds of inactivity. Changing the task’s terminal run leaves the iOS viewer open. The page returns to its previous zoom and the panel fits the Mac again.

## Transport

The client requests one frame at a time via `POST /api/session-browser` over the existing pinned TLS connection. The listener gets the viewer ID from the authenticated grant. It accepts a task, optional tab and cursor, dimensions of 64–2048 points per side, an optional low-data preference and an optional normalized tap or vertical scroll. A close request names the viewing session by UUID and carries no gesture. It rejects extra fields. No arbitrary URL, script, file path or operating-system input event is accepted.

The host takes a [WebKit snapshot](https://developer.apple.com/documentation/webkit/wksnapshotconfiguration) of the page after screen updates. For a native tab it captures just the task content and composites embedded web views and terminal surfaces. [VideoToolbox](https://developer.apple.com/documentation/videotoolbox/encoding-video-for-live-streaming) encodes the pixels as HEVC with inter-frame prediction. A resize or lost cursor starts a new prediction chain. The response contains one compressed access unit, decoder parameters, tab names and IDs, and opaque document and frame identifiers. Only the pending request receives the reply. The listener checks the grant again before returning it. No cookies or DOM are transferred.

On Wi-Fi the client asks for up to 30 frames a second while the page changes, counting the trip itself, so a slow answer adds no wait of its own. Both ends turn off Nagle’s algorithm (`client::keep_alive`): with it, the last packet of a frame waited for an acknowledgement. On cellular, expensive or constrained networks it asks about six times a second (165 ms, the trip counted) and lowers the HEVC target from 2.5 Mbps to 650 kbps. The picture is as large as on Wi-Fi, two pixels to a point and at most 1920 on its longest edge (840 × 1424 on an iPhone Air): a page that stands still is sent once, so sharpness costs nothing while nothing moves. Over 5G a tap showed as soon with it as with 638 × 1080, 137 ms at the median, and the first moved picture of a scroll came within 152 ms either way. Enable **Settings → Remote Tabs → Always reduce streaming data** on iOS to use these settings on Wi-Fi too. Actual traffic depends on content and latency.

When the pixels match, the host sends only metadata and the client waits longer between reads, 250 ms at most. Input wakes the client. Scrolling goes out as the finger moves: each request takes all the distance since the last, so a slow link takes bigger steps rather than falling behind, and a flick goes on by itself. A scroll while the page loads does nothing. A tap is of the frame the finger went down on. When another came meanwhile, it still counts if the two look the same within 44 points of the finger. An opening read can retry with bounded backoff while the old stream closes. Taps are taken once a decoded frame has reached the screen. iOS drops about one frame in ten on its way there and says so at once, and the client then draws the same one again. Before a click, the Mac takes a fresh snapshot and compares its pixels near the finger with the last frame. A change there skips the tap; one elsewhere on the page does not. The viewer then shows the updated page and asks you to tap again. Scrolling checks the document and viewport without requiring every pixel to stay still. While a finger is down and has not moved, the client asks for no new frame. Requests carrying input are never automatically replayed: when one fails, the stream begins again and shows what came of it.

Core Image turns a picture the right way up itself when it draws into a layer’s drawable, and does not for another texture. `BrowserVideoRenderer` therefore turns nothing, and its test draws into a drawable.

The paired clients negotiate gzip for JSON responses of at least 1 KiB, including task status and transcripts. The client limits both compressed and decoded sizes. Terminal sockets and live event feeds negotiate [LZ4 compression](README.md#compression-on-paired-connections) separately. Pairing stays uncompressed.

Cellular access requires a reachable host address, for example over a private VPN. Use the Mac’s reachable address and listener port for pairing. Compression does not provide network routing or a relay.

## Two-device check

1. On the Mac, open an authenticated page and a second tab in one session. Change some in-page state without saving it.
2. From a paired phone or Mac, open Tabs. Verify the same state and account. Rotate the phone or resize the pane and check the layout. Tap and scroll.
3. Switch tabs and confirm the previous page returns locally. Resize the host window and check the page still matches the receiver. Choose **End Remote View** and verify that the remote viewer stops.
4. Reconnect, disconnect the viewer, and verify the tab returns after the timeout. Revoke the pairing and check that no further frames arrive.
