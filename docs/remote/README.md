# Cascade Remote

The [iOS client](../../ios/README.md) now pairs with the Mac Remote listener over a reachable network. Start with [the current design](06-ios.md) for supported features and the steps towards cross-network access.

| Document | Scope |
|---|---|
| [08-anywhere.md](08-anywhere.md) | Reaching a paired Mac from another network: iCloud introduction, direct connection, invitations, notifications, signing |
| [09-realtime.md](09-realtime.md) | QUIC beside TCP, the live draft, a message typed once, dictation over a lost network |
| [07-browser.md](07-browser.md) | Task tabs, shared viewport sizing and HEVC streaming on Mac and iOS |
| [06-ios.md](06-ios.md) | iOS implementation, CloudKit invitations and WebRTC plan |
| [05-mac-to-mac.md](05-mac-to-mac.md) | Mac host, code pairing, TLS listener and terminal relay |
| [01-requirements.md](01-requirements.md) | Original requirements |
| [02-research.md](02-research.md) | Initial platform research |
| [03-architecture.md](03-architecture.md) | Historical proposal |
| [04-plan.md](04-plan.md) | Historical estimates and dependencies |

Documents 01–04 predate the current Mac listener and the replacement of serve-sim. The shared bearer secret, WebSocket terminal and simulator page in those documents are superseded.

## Compression on paired connections

Mac and iOS share the Rust client and record codec in `crates/cascade-backend/src/remote/`. The TLS handshake offers `cascade-lz4-v1` and HTTP/1.1 through ALPN. Only a connection that selected `cascade-lz4-v1` uses the new request and stream encodings. With HTTP/1.1 or no ALPN, peers keep the original request, terminal and event formats. Pairing stays uncompressed. Negotiation adds no request and never requires repeating a command.

- **Terminal** — The upgraded `cascade-pty` connection carries JSON lines in both directions. For a line of at least 512 bytes, either peer can replace the entire line and newline with one smaller [Apple LZ4 frame](https://developer.apple.com/documentation/compression/compression_lz4). The receiver recognizes the binary frame by its block header and checks block lengths through its end marker. Each frame decodes to one JSON record. Ghostty, the PTY daemon and the CLI use their usual local interfaces.
- **Events** — The server filters each event for the receiving client first. SSE data is either plain JSON or `lz4:` followed by a base64 Apple LZ4 frame. The same 512-byte cutoff applies, and the encoded text must be smaller than the original. Small invalidations and keepalives stay plain.
- **Requests and responses** — Authenticated JSON requests of at least 512 bytes can use gzip when it saves more than 32 bytes. The listener checks the token before decompression and caps both sizes at 1 MiB. Clients request gzip for JSON responses, which the host enables from 1 KiB independently of ALPN. [Remote tabs](07-browser.md) use HEVC for video.
- **Latency and limits** — Each message stands alone. Neither side waits for another message to compress a batch. Encoding and decoding still cost CPU. The terminal relay limits each record to 4 MiB and iOS accepts up to 1 MiB. Events are limited to 16 MiB on receipt. Invalid compressed records end the stream.
