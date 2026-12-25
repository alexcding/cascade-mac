# Cascade Remote

The [iOS client](../../ios/README.md) now pairs with the Mac Remote listener over a reachable network. Start with [the current design](06-ios.md) for supported features and the steps towards cross-network access.

| Document | Scope |
|---|---|
| [06-ios.md](06-ios.md) | iOS implementation, CloudKit invitations and WebRTC plan |
| [05-mac-to-mac.md](05-mac-to-mac.md) | Mac host, code pairing, TLS listener and terminal relay |
| [01-requirements.md](01-requirements.md) | Original requirements |
| [02-research.md](02-research.md) | Initial platform research |
| [03-architecture.md](03-architecture.md) | Historical proposal |
| [04-plan.md](04-plan.md) | Historical estimates and dependencies |

Documents 01–04 predate the current Mac listener and the replacement of serve-sim. The shared bearer secret, WebSocket terminal and simulator page in those documents are superseded.
