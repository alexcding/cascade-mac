# Realtime sync

How what is typed, said and shown goes between a paired device and its Mac with as little wait as the network allows. It
goes for an iPhone, an iPad and another Mac alike, but for dictation, which is the phone's.

Status: built and tested on simulated networks (`remote/quic_tests.rs`, `remote/bench.rs`) and with stand-ins for the Mac in the
iPhone's tests. **Not yet run between real devices**, nor with several phones and Macs at once.

## One connection, many streams

There is one port, and no port for each feature. The Mac takes TLS over TCP on it as before, and QUIC over UDP on the same
number (`listener::serve_quic`). A device connects over TCP at once, and tries QUIC behind it (`remote/quic.rs` `climb`), as a
browser goes to HTTP/3. Once QUIC has answered, everything new goes over it:

- Each request has a stream of its own, with no connection to make first, and a lost packet holds up only the stream it was of.
- What a person waits on goes first (`quic::urgency`): typing, dictation, Send, commands, terminals and the event stream; then
  reads; then files, pictures and video.
- Another network's tunnel ([Connect from anywhere](08-anywhere.md)) is QUIC too, and has the same order.

Where UDP does not pass, or the Mac is an older one, it stays on TCP, and QUIC is tried again after five minutes. A Mac that spoke
QUIC before is asked again after five seconds, then ten, and so on up to that. Pairing is TCP's alone. The port is open to anyone on the
network, so until a token is shown a connection has 16 streams, and about 1 MB of the Mac's memory at most
(`punch::UNPROVEN`, `listener::HEADERS`).

### When a network goes without a word

A lost Wi-Fi closes nothing. The phone hears from the Mac each second at least; a line that owes an answer for a second is doubted:
reads that wait on it are asked again elsewhere, and new requests go another way, over TCP if need be. It is closed after 12
seconds, and used again if it speaks before. When another was made meanwhile, what is open on the old one, a terminal or a command, goes
on there, and it is closed once nothing is. Nothing that changes something is asked twice by the transport.

`CASCADE_REMOTE_TCP=1` keeps a Mac, and what connects to it, or a test to TCP, to see which of the two a fault is in.

## The draft

`POST /api/session-input` compares and sets, as before (`previous`, `replacement`). There are no timers left. Another Mac's message box
keeps the same draft by the same code (`DraftSync`, `RemoteDraft`); there, edits that meet are both kept, one under the other:

- **From the phone** an edit goes as it is made. One is on its way at a time, and what is typed meanwhile goes together in the next.
- **From the Mac** it comes on a read the Mac holds until its draft is not `seen`, ten seconds at most (`wait`). A Mac that knows of
  neither answers at once, and is asked again every half second, or two seconds with the keyboard away.
- **Both at once**: edits in different places of the last text both had are both kept (`DraftSync.join`), and the caret stays with its
  words. Where the Mac's draft is gone, sent from
  there or thrown away, only what was added here since stays. Edits that meet are the person's to settle; meanwhile each side keeps its own, and Send sends the phone's and
  leaves the Mac's where it is.
- **After the Mac's app starts again** under a session that goes on, its draft is empty though none was sent. One that never held any
  takes the phone's (`SessionInput.fresh`).

## A message is typed once

`POST /api/session-input/send` carries an `id`. The phone asks again with it for up to 30 seconds while the network is gone, and the
Mac answers with what came of the first (`DictationService.send`, the last 32). `was` is what the Mac's draft may be of the phone's,
so the draft need not be brought up to date first and only the phone's own words are cleared. A message the phone last knew to be the
Mac's draft, where that is empty now, was sent or thrown away there, and is refused. Send waits for an edit already on its
way, which would otherwise be made after it. With many edits lost on the way only the latest go in `was` (`DraftSync.known`), as the Mac
takes 160 KB. An older Mac takes a message only when its draft is the same: the phone brings it there and
asks again. A message of files alone is not asked for again, as an older Mac could not tell it from a new one.

## Dictation

The pieces of a recording are numbered. One whose answer did not come is sent again for up to 25 seconds, while the microphone goes
on, and the Mac takes it once: the same number again is answered as it was, the last piece and the words included. The Mac lets go of a
recording it has heard nothing of for 30 seconds. It says that it takes a piece once (`once` in its answer), and is then given four seconds
for each; an older Mac refuses one sent again, so it has fifteen (`pool::PIECE`).

## Video

The simulator and a tab's pictures are as in [07-browser.md](07-browser.md): late pictures are skipped before the encoder. They have the
lowest place, so they give way to typing. They are not a stream each: one picture is made from the one before, so one that is
lost holds up those after it either way. A Mac that shows another Mac's tab still asks for a picture at a time.

## Measured

`remote::bench`, a debug build behind a simulated network, one run each, TCP against QUIC:

| | Wi-Fi, 6 ms | Mobile data, 60 ms | Weak signal, 250 ms |
|---|---|---|---|
| Something sent, no connection open | 27 → 21 ms | 198 → 142 ms | 779 → 574 ms |
| Back in the app, all lists read | 39 → 35 ms | 284 → 205 ms | 1044 → 867 ms |

Over a connection that is open the two are the same: one trip. The first read of a long conversation is a little slower over QUIC (427 →
567 ms on mobile data in one run). That flatters TCP: the
simulated network answers TCP itself, on the spot, so TCP starts at full speed there, which it does not over a real one, while QUIC finds its
speed over the whole trip. Asked beside a 700 KB download at 1 MB/s and 30 ms, a small request took 77 ms in the middle and 300 at most.
The bench's cut is told to TCP and not to QUIC, so its line for one compares nothing: over QUIC it is the silence above, 3.7 to 5.9
seconds with the Mac's times, which look less often than the phone's.
