# Receiving on this Mac

[Luch for macOS](../README.md) · [All docs](README.md) · [Docs portal](https://luch-stream.github.io/)

**Receive on This Mac** in the menu (or `luchctl receive on`) makes the Mac a Luch receiver as well: it announces
itself as `_luch._tcp`, takes one sender at a time and shows its screen in a window. Any Luch sender can use it:
another Mac, luch-linux, luch-win, the iOS app. While it is on, the menu says who is shown and has **Stop
Showing**; **Receiver Window** has Show Window, Full Screen, Always on Top, Show Stats (an overlay of fps, decode
time, lost and dropped frames) and Take New Senders. The choice is kept across launches. This Mac's own receiver is
left out of its list of receivers.

**Sound and no picture** (PROTOCOL.md 4): sound or the sender's stats and not one video datagram for 5 s is said in the
middle of the window (and in the menu) in plain words, in English, Russian, Ukrainian or Italian by the Mac's
languages, with the reason from the sender's stats: its shared app or window hidden, its screen off, no picture made
(0 fps), or sent and lost on the way. The words go when the picture comes; the log has the `viewer: no picture ...`,
`viewer: video from ..., N ms after the start` and `viewer: mirror ended: ... datagrams= sound=` lines, and a problem
report the last session shown here. As a sender the Mac says in `sender_stats` what its capture shows (`app_hidden`
when the one window shared is minimized or its app hidden, `screen_off` when the display sleeps or the screen is
locked) and tells its person in a notification when the shared window goes off the screen.

It is a receiver as the TV is (PROTOCOL.md 3a, 4): beside its plain port it announces a TLS port (`tls=` in its TXT,
47802 when free) with a certificate of its own (`receiver-cert.pem`, `receiver-key.pem`, made once next to the
sender's). A sender that pairs (luchd, luch-win, another Mac) shows nothing the first time but asks for the code this
Mac shows in a small panel, with Deny; both sides then pin each other's certificate (`receiver-paired.json` here) and
later connections need nothing. Each session's frames come sealed with a key of that session and are opened before
anything in them counts. A sender that cannot pair is asked about with Allow and Deny each time; three refusals within
an hour leave its key and address unasked for an hour. **Forget Paired Senders** under Receiver Window makes each of
them pair again.

**Ask for the Screen** in the menu (or `luchctl ask [device]`) asks another computer or phone for its screen
(PROTOCOL.md 4n): it lists the devices nearby that take requests, looked for only while the list is open. A device that
was never shown here has to be once first, which pairs the two. Its person is asked there; the window here says how it
goes, and Cancel withdraws the question. If this Mac does not receive yet, it starts to, until Luch quits. A screen
asked for takes the place of one already shown, without a question, and comes also while **Take New Senders** is off.
After a yes the screen has 20 s to come. The request goes with the receiver's certificate, over the network the device
was found on, only to the certificate it paired with.

**Controlling the shown computer** (PROTOCOL.md 4i): when the sender can be driven (luchd, Luch for Windows,
another Mac; it says "input" in its hello), a line at the bottom of the window says "Click the picture to control …".
The first click (or key) asks the sender; its person allows it once or always. Then the window sends:

- the mouse at its place in the picture (the bars around it are taken out), its five buttons, the wheel (a
  trackpad's scrolling is smooth);
- the keyboard by key position; key repeat is the sender's own. To a sender that is not a Mac (its hello's `app`
  says so) ⌘ goes as Ctrl and Ctrl as the Super/Windows key, so ⌘C, ⌘V and ⌘Z do there what they do here;
  **Send ⌘ as Ctrl** under Receiver Window turns that off or on, kept per sender;
- a drawing tablet's pen with pressure, tilt and rotation;
- gamepads (GameController), while the window is in front.

**⌃⌥** (Control and Option together) gives the keyboard and the mouse back to this Mac, and so does the window losing
focus; a click on the picture takes control again without asking. macOS keeps its own shortcuts (⌘Tab, ⌘Space,
Mission Control, ⌃←/→): they never reach an app. When the session is sealed and the sender asks for it, the input
datagrams are sealed too (input-v1).

Another computer that wants the screen while one is shown is asked about too (Allow ends the show, its sender hears it
was replaced); the same computer on another connection takes it at once. Media is taken only from the address of the
control connection, and a message the receiver does not know is answered with an error naming it.

Video is decoded by `VTDecompressionSession` (H.264, HEVC, and AV1 on M3 and later) and handed to the display layer
already decoded, so
the receiver reports an honest `decode_ms`; those measurements are remembered and offered back to senders as
`bench`, so their codec choice starts from real numbers. Audio is Opus or raw PCM (`hw.audio` lists Opus first, PCM
second; Receiver Window ▸ Prefer PCM Sound puts PCM first), played through `AVAudioEngine` by the same playout as
luch-recv's (Sources/LuchPlayout/Playout.swift): it waits for the network's 95th percentile, never more than 30 ms; a
lost frame is made up from the sound's own period, a stall is stretched over a period at a time and what it left
behind caught up by leaving periods out, and every start, stop and jump is a fade or a cross-fade, never a click. A sender that goes quiet is asked for a keyframe after 5 s and let go after 10 s (not while its sound or stats still come: its missing picture is said instead);
one that sends nothing at all for 4 s is gone. The window keeps its place between launches.

The welcome lists the hardware decoders as `video/avc`, `video/hevc` and `video/av01` (Android's names; `dec=` in the
TXT record says `avc,hevc,av1`). Its `prefer` follows Android's bench rule: the fastest measured codec, with codecs
within 0.5 ms of it counted as tied and the tie going to the better compression (AV1, HEVC, VP9, H.264). A codec that
decodes here but has not been measured yet counts as tied: nothing on Apple hardware encodes AV1, so the first AV1
session times it, and if AV1 turns out slower the next welcome prefers the faster codec. On an M5 Pro the hardware
decodes a 1080p frame in about 1.4 ms in AV1, 1.3–1.5 ms in HEVC and 1.5–1.8 ms in H.264.

An AV1 frame comes as one temporal unit in the low-overhead OBU format, the way MediaCodec, VA-API and NVENC write
it and an IVF file holds it, with the sequence header in every key frame. The receiver builds the `av1C` record
from the sequence header for the format description, and gives VideoToolbox the OBUs without temporal delimiters
or padding, each with its size field.

`LuchViewer.app` is the same receiver on its own, with its own menu bar item:

```sh
./Tools/make-viewer.sh
open .build/LuchViewer.app
luch list                       # the Mac now appears as a receiver
luch mirror "<Mac name>"        # or pick it from a sender's menu
```

Receiving needs Local Network access (Bonjour and the control channel), not Screen Recording.
