# Connect from anywhere

A paired iPhone or iPad reaches its Mac from another network, with no VPN, no port forwarding set up by
hand and no Cascade server. iCloud introduces the two devices; they then connect to each other directly.

Status: built, and run on 2026-12-25 between an iPhone and the released Mac app through Production iCloud: the offer and the
answer work. The connection from mobile data was measured the same day with this code and a test in place of iCloud: a carrier that
changes ports, and a Mac behind two routers that forward none, met 5 times of 5, four within half a second and one after 6.5.
**Not yet run whole**: mobile data, iCloud and a Mac app that searches for a port, together. Until a
build is signed as below the feature is off and nothing offers it. Routes, the QR code and the connection history
need none of it.

## How a connection is made

1. The phone cannot reach the Mac at any saved address. It opens one UDP socket and asks two STUN servers what
   address its network shows the world. It goes on asking the saved addresses meanwhile, every five seconds.
   It does not wait for them to fail: this starts a second after the first is tried, 0.3 seconds on mobile data.
2. It leaves an **offer** in the person's private iCloud database, in the Mac's own zone
   (`remote-<fingerprint>`): its addresses, an expiry of 90 seconds, and an HMAC over both made with the
   pairing token's hash. The token is not in it.
3. A push tells the Mac's app (`RemoteMeeting`; it also looks by itself every 10 seconds, as iCloud may hold a push back, and every 3 for a while after a phone was connected), which hands the offer to the backend
   (`POST /api/remote/tunnel`, `tunnels.rs`). The backend takes only an offer whose HMAC matches a paired
   client's token, once, while remote access is on.
4. The backend opens a UDP socket of its own, asks STUN and the router (`mapping.rs`: NAT-PMP, PCP or UPnP,
   through macOS) and starts sending a byte to each of the phone's addresses. The app leaves the **answer**.
5. The phone dials all the Mac's addresses at once over QUIC and keeps the first that shows the pinned
   certificate. Both sides sending is what makes each router take the other's packets for replies.
   Many mobile networks give the phone **another port for every address** it sends to, so the one STUN saw is not the one
   the Mac's router would have to let in. Both ends see that in the offer (`punch::port_varies`) and search as well: the
   phone opens 256 sockets to the Mac's public address, each with a port of its own out there (`search`), and the Mac
   sends a byte to 100 of the phone's ports a second, most at random and some near those seen (`probe`), each of which its
   router then lets in for about half a minute. The first pair to meet carries the connection, and the rest are closed. It
   takes up to 25 seconds, and about 600 KB of the phone's data when it finds none.
6. Every request, stream and terminal to that Mac is then a stream of that connection (`client::Route::Tunnel`), the urgent ones first ([Realtime sync](09-realtime.md)),
   served by the listener's own router and token check, less pairing. Both iCloud records are deleted.

A tunnel outlives a phone that is locked for a few minutes, where iOS leaves it its socket: both ends keep it for five minutes of silence, and the Mac sends to it every
10 seconds so its router stays open. The phone looks at it as it wakes and gives it up after 2.5 seconds without an answer (12 while awake).
A phone not heard for 20 seconds counts as away: its event stream ends, so it is sent its notifications, and the
tunnel stays for when it is back. It ends when the phone goes quiet for longer, is revoked, makes a newer offer, or remote access or
Connect from anywhere is turned off (`POST /api/remote/tunnels`), and its port with it. A connection to the port
that shows no token within 10 seconds is ended, and is never taken for the phone. Nothing is open to the internet in between. When the phone changes network it starts again.

## Routes

The phone tries every address it knows of the Mac and keeps the first that shows the pinned certificate
(`ios/Transport/src/roads.rs`), beginning with the address that worked last. The Mac says what its addresses are whenever it is
reached (`GET /api/reach`). When none answers, the phone goes through iCloud as above. When it changes network,
everything is looked for again.

## Pairing by QR code

The code beside the pairing code (Settings → Remote → Show Code) is a link:
`cascade-pair://mac?id=…&name=…&token=…&until=…&at=…`. It has the Mac's fingerprint and addresses, and a token that lets
its reader in at once, once, while the pairing code is shown. It works where the phone reaches one of those
addresses; from another network, an invitation does.

## Inviting someone else

A person with another Apple Account cannot see the Mac's zone, so the Mac makes one for them.

1. Settings → Remote → Invite someone. The backend keeps an invitation (`invitations.rs`) for three days, and
   the app makes the zone `invite-<Mac>-<id>` with a zone-wide `CKShare` for one participant, whose
   link (`oneTimeURL`) the first person to open it takes up. In the zone is the invitation: the Mac's name,
   fingerprint and address, and the invitation's token.
2. Opened on their iPhone or iPad, the link brings up Cascade (`InvitationInbox`), which reads the invitation,
   and leaves an offer in that zone when they press Connect.
3. The invitation's token opens a tunnel that answers `POST /pair/request` and nothing else. The Mac's app asks:
   Allow or Don't Allow, with the person's name when iCloud tells it.
4. Only on Allow does the backend make a client, with a token of its own given over the tunnel. The invitation
   is gone, and the client takes its id. A yes is good only while the device is asking.

From then on the device is as any paired one: it has the same access to tasks, terminals and projects, on every
network. Pairing it again by code keeps its zone (`remote_guests`). Removing it in Settings deletes the zone, and with it the share (`RemoteMeeting.changed`). Each Mac
clears only zones named for its own fingerprint, since the Macs of one account share a database.

An invited **Mac** is not supported: only the iPhone and iPad app dials tunnels.

## Notifications

When an agent finishes or needs an answer, and the phone is not listening to the Mac, the backend tells the Mac's app
(`news.rs`, a `remote-news` event with the places to tell it at), and the app leaves a record there: `RemoteFinish` or
`RemoteAsk`, one of each to a zone, replaced by the next. The phone is subscribed to them, and Apple's push says only "An agent finished." or "An
agent needs your answer."; never put a task's name or an agent's words in one. Which task it is about is encrypted in
the record, and read when the notification is tapped. A state must stand five seconds to be told.

- It is off until turned on in the phone's Settings, which tells each Mac (`POST /api/notifications`). The Mac's Settings →
  Notifications has the same switch for each paired device (`POST /api/remote/clients/{id}/notifications`): either turns it on or
  off, and the last one said stands. The phone's own switch still has to be on for iOS to show anything.
- What is told follows the Mac's kinds there, Agent finished and Agent needs input (`notify_agent_done`, `notify_agent_asks` in
  the config, on unless turned off), which its own banners follow too.
- A subscription belongs to the Apple Account, not to the device: another iPhone or iPad of the same account with Cascade
  may show the notification too, and so may another Mac with Connect from anywhere on (not yet tried on two Macs).
- A Mac forgotten on the phone while it is away is told to stop once it can be reached (`MacRoads.silenceForgotten`);
  the phone gives up on it after 30 days.

## What each party learns

| Party | Learns |
|---|---|
| iCloud | The two devices' addresses, encrypted, in the person's own private database, until deleted; when an agent finished or asked |
| An invited person | The Mac's name, addresses and fingerprint, and once allowed what any paired device does |
| STUN servers (Cloudflare, Google) | That an address asked what its address is |
| Anyone who writes to the iCloud zone | Nothing that opens a connection: the offer's HMAC and the certificate pin both fail |

## When it cannot work

- The Mac is asleep, off, or Cascade is not open.
- The devices use different Apple Accounts and the phone was not invited (above).
- The network blocks UDP, as some offices and hotels do.
- The search for a port finds none, which is rare, or the **Mac's** own network is the one that changes ports, for which
  there is no search. Turning on UPnP or NAT-PMP in the Mac's router fixes either, as does IPv6 on both ends. Behind two
  routers it does not: the inner one can only forward a port of the outer one's network. Put the outer one (often the
  provider's modem) in bridge mode, then turn it on in the other.
- The macOS firewall is set to block all incoming connections.

Nothing passes the traffic on in these cases: the phone says the network did not allow a direct connection. Pairing with
the Mac's address on a VPN still works, and needs none of this.

## Signing

Both apps need the container `iCloud.com.alexcding.cascade`. **A container can never be deleted or renamed**,
so it is made once, on purpose.

| Build | What turns it on |
|---|---|
| Mac, Debug | `macos/Signing.local.xcconfig`, copied from its `.example` |
| Mac, release | `package-direct.py --provisioning-profile <Developer ID profile>` with iCloud and Push Notifications for `com.alexcding.cascade` |
| iOS | Build setting `CASCADE_ICLOUD = YES`, with iCloud enabled for `com.alexcding.cascades` |

Invitations need one more capability on the Mac's App ID, for links that work once:
`com.apple.developer.icloud-extended-share-access` with `InProcessOneTimeLinks`. CloudKit ends an app that makes such a
link without it, so `RemoteCloud.invites` reads the signature first and Invite is disabled in a build that lacks it.
`package-direct.py` signs with it when the profile grants it, and warns when not.

Every build uses CloudKit's Production environment, one from Xcode too (`ios/Cascade.entitlements`,
`CascadeCloud.entitlements`): one in Development never sees one in Production. A Mac Debug build has a data folder, and so
an identity, of its own: pair the phone with it as with another Mac. The three record types, `RemoteSignal`, `RemoteAsk` and
`RemoteFinish` (each with one field, `payload`, encrypted bytes), make themselves only in Development.
Not yet tried: whether CloudKit takes a subscription to a type nothing was saved of. The Mac's comes before the first
offer and the phone's before the first news, so if either is refused in the new container, add the three types in the
CloudKit Console by hand. Deploy them to Production in the CloudKit
Console before the first release.

Measured on an iPhone on mobile data whose carrier changes ports, to a Mac behind two routers (2026-12-25): 12 of 15
tries met. Of the three lost, one had heard from a single address server, so nothing was searched for (`reflexive` now
waits for a second), and one held on to a connection the Mac never had (`punch::confirmed` now asks the Mac before one
is taken, and the search goes on meanwhile). The third's cause is not known. After that 14 of 14, 4 to 9 seconds from
the app's start, about 3 of them iCloud's. A new reply was on the phone's screen about half a second after it was written.

## Finding out what went wrong

- iPhone: Settings → Devices → Connection History has each connection lost, the way it went, how long it was up and
  why, and for one that could not be made why iCloud's introduction failed too. The Mac is told of them when the phone is back (`client_dropped`).
- Mac, Activity → Remote: `tunnel_offered` (`forwarded`: the router forwarded a port; `port_varies`: the phone's carrier gives it another port
  for every address. `false` and `true` together
  is when both ends search), `tunnel_open`,
  `tunnel_unreached` (answered, but the phone never got through), `tunnel_closed`; for invitations `invitation_made`,
  `invitation_asked`, `invitation_cancelled` and `client_paired`; for notifications `notified`.
- Mac, iCloud's side: `log show --predicate 'subsystem == "com.cascade.app" && category == "remote"'`, and the
  caption under Settings → Remote → Connect from anywhere.
- iPhone, with its log at hand: a cable to the Mac is a local network, and is used as one. Start the app with
  `CASCADE_ANYWHERE_ONLY=1` to leave out every local address, with Wi-Fi off:
  `xcrun devicectl device process launch --console --terminate-existing --environment-variables '{"CASCADE_ANYWHERE_ONLY":"1","OS_ACTIVITY_DT_MODE":"YES"}' --device <id> com.alexcding.cascades`.
- What a network allows: `cargo test --manifest-path crates/cascade-backend/Cargo.toml --lib what_this_network_allows -- --ignored --nocapture`.
