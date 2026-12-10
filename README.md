# Luch — macOS and iOS

Linux sender: [luch-linux](https://github.com/Toxblh/luch-linux) · Receiver: [luch-android](https://github.com/Toxblh/luch-android) · Windows sender: [luch-win](https://github.com/Luch-stream/luch-win)

Luch mirrors a screen to an Android TV, a projector, a phone or another computer with the latency of game streaming.
This repository holds the Apple side of it: the Mac as a **sender** (its screen and sound to a TV), the Mac as a
**receiver** (another sender's screen in a window), and an **iOS app** that does both on an iPhone or iPad. All of it
speaks the protocol of [PROTOCOL.md](https://github.com/Toxblh/luch-android/blob/main/PROTOCOL.md), so the same
receivers and senders work with it unchanged.

Русский: [docs/OVERVIEW.ru.md](docs/OVERVIEW.ru.md#установка).

**A *To TV* button on every web video:** the Luch extension for Chrome, Edge, Brave and other Chromium browsers (Luch must be installed here too).

<a href="https://chromewebstore.google.com/detail/luch-%E2%80%94-send-videos-to-a-t/ekjbcgaelnobmdedabnbedpflgphhdfk"><img src="https://img.shields.io/chrome-web-store/v/ekjbcgaelnobmdedabnbedpflgphhdfk?style=for-the-badge&logo=googlechrome&logoColor=white&label=Add%20to%20Chrome&color=4285F4" height="28" alt="Luch for Chrome: send a page's video to a TV (Chrome Web Store)"></a>

## Install

1. **Download** `Luch-macOS-…-arm64.zip` from the [latest release](https://github.com/Luch-stream/luch-mac/releases/latest)
   (a Mac with Apple silicon, macOS 14 or newer). Safari unpacks it into Downloads.
2. **Drag Luch to Applications.** Opened from Downloads instead, it offers to move itself there.
3. **Click the ray** <img src="docs/images/ray.png" width="23" alt="the ray"> **in the menu bar, pick your TV**, then
   **Mirror Screen**. Open Luch on the TV first, on the same Wi-Fi: that is when it shows up in the list.

<img src="docs/images/welcome.png" width="304" alt="Luch is in the menu bar: click the ray, then pick your TV">
<img src="docs/images/menu.png" width="308" alt="The menu: Update to 0.5.1…, Living Room TV, Find Receivers, Settings">

The first time, Luch says where it is and offers **Start Luch when I log in** (ticked).

### The first open: "Luch Not Opened"

The releases are signed ad hoc and not yet notarized by Apple, so macOS stops the first open of a downloaded Luch.
Once, then never again:

- **macOS 15, 26 and 27**: the first double-click says **"Luch" Not Opened**: click **Done** (not Move to Trash).
  Open **System Settings › Privacy & Security**, scroll down to **"Luch" was blocked to protect your Mac** and click
  **Open Anyway**, type your password (or use Touch ID), and click **Open Anyway** once more in the window that
  follows. The button is there for about an hour after the blocked open.
- **macOS 14**: Control-click (or right-click) Luch in Applications, choose **Open**, then **Open** in the window
  that asks. The way through System Settings above works too.

<img src="docs/images/gatekeeper-not-opened.png" width="260" alt="&quot;Luch&quot; Not Opened. Apple could not verify &quot;Luch&quot; is free of malware">
<img src="docs/images/gatekeeper-open-anyway.png" width="740" alt="System Settings, Privacy &amp; Security: &quot;Luch&quot; was blocked to protect your Mac. Open Anyway">

(Both from macOS 27; macOS 15 and 26 show the same words.) Apple's page about it:
[Open a Mac app from an unknown developer](https://support.apple.com/guide/mac-help/mh40616/mac). From a terminal,
`xattr -dr com.apple.quarantine /Applications/Luch.app` does the same. A notarized release will open with a
double-click.

### What macOS asks, and when

Nothing is asked at launch but the local network; everything else the first time it is used, after a sentence of
Luch's own that says what it is for and what to click.

| macOS asks for | When | What for |
|---|---|---|
| Local Network (macOS 15 and later) | the first launch, after Luch says where it is | finding TVs and talking to them |
| Screen Recording | the first **Mirror Screen**: Open System Settings, turn on Luch, **Quit & Reopen**, then Mirror Screen again | this Mac's screen and sound |
| Accessibility | **Allow TV to Control This Mac**, or the TV remote's first play/pause key | the TV's keyboard, mouse and media keys |
| Microphone | **Calibrate with Microphone**, or finding a TV by its sound | timing several TVs, hearing a TV's address |
| Camera, Bluetooth, Location | finding a TV by its QR code, over Bluetooth, connecting directly | only while asked to |
| Notifications | an update, or a TV that ran into a problem | one notice each |

Until the releases are signed with a Developer ID, macOS ties Screen Recording and Accessibility to each build: after
an update it asks for them once more (the update says so).

### Updates

Luch looks for a new version at launch and once a day, says so once in a notification and then at the top of its menu:
**Update to 0.5.1…**. One click: it downloads the release, checks it against the SHA-256 published with it and checks
its signature, puts it in place of itself and starts again, in a few seconds. Never while something is shown: until
mirroring, a cast or a group ends, the menu says it installs when the TV is done. The check asks GitHub
(`api.github.com/repos/Luch-stream/luch-mac/releases/latest`) and sends nothing about this Mac: no cookies, no
identifiers. **Settings › Check for Updates Automatically** turns the checks off; **Check for Updates…** in the menu
asks now.

<img src="docs/images/update.png" width="260" alt="Update Luch to 0.5.1? Update, Later, What's New">

Once the app is signed with a Developer ID, an update is taken only if it is signed with the same team's Developer
ID; the ad hoc releases take any intact signature, so until then the published SHA-256 is what vouches for the zip.
In a terminal, `luchctl update` says what is known, `luchctl update check` asks now, `luchctl update install`
installs (once nothing is shown) and `luchctl update auto on|off` is the setting.

`luchctl` itself: Luch links it into Homebrew's `bin` at every launch; on a Mac without Homebrew, **Settings ›
Advanced › Install the luchctl Command…** puts it in `/usr/local/bin` with an administrator's password. The browser
extension's host (`luchctl browser install`) is set up at every launch for the browsers there are.

| Part | What it does |
|---|---|
| `Luch.app` (`Sources/LuchApp`) | The menu bar app: mirrors this Mac's screen and sound, casts files and links, presents, plays on several TVs in step; with **Receive on This Mac** it is a receiver too. |
| `luchctl` | The app from a terminal, with Tab completion for zsh, bash and fish. |
| `luch` | The sender's engine without the app, for testing and for receivers found by address. |
| `LuchViewer.app` (`Sources/LuchViewer`) | The receiver alone, as its own app. |
| `ios/` | The iOS app: a receiver, and a sender through a broadcast extension. |
| `receiver/` | A patch for luch-android's receiver that makes it a better partner for this sender. |

The sender in this repository grew in luch-linux's `macos/` directory and moved here with its history; the
receiver, the iOS app and the receiver patch were made here. `docs/OVERVIEW.ru.md` is a Russian overview of this repository's earlier
sender, how it was checked and the receiver patch.

| Part | What it uses |
|---|---|
| Capture | ScreenCaptureKit: display, NV12 video range, cursor drawn in; the size follows the client |
| Audio | ScreenCaptureKit system audio → libopus, 48 kHz stereo, CBR 128 kbit/s, 20 ms frames; raw PCM for a receiver without Opus or by choice (Sound Format) |
| Video | VideoToolbox H.264 or HEVC, real time, no B-frames, IDR on request, Annex-B with SPS/PPS before every IDR |
| Discovery | DNS-SD (Bonjour), a sweep of the LAN, Bluetooth LE, the TV's sound and its QR code; every socket is pinned to a LAN interface, never a VPN's |
| Control | Unix socket + JSON, the stand-in for the Linux sender's D-Bus API |
| Receiving | DNS-SD announcement as `_luch._tcp`, VideoToolbox decode (H.264, HEVC, AV1 where the chip has it) with honest timing, Opus or raw PCM through a jitter buffer that waits at most 30 ms for the network, stretching the sound over a stall and catching up after, without a click |

IPv6 works end to end (PROTOCOL.md 2, luch-parity spec/addresses.json): DNS-SD resolves every address of a receiver,
both families, and takes IPv4 first, a global or unique-local IPv6 address when there is none, a link-local IPv6 one
with its zone (`fe80::…%en0`) after that (`pickAddress`, LuchProto's `HostAddress`). The plain and TLS control
channels, the probe, the media, the ask port and the file server the TV fetches from all take either family, bound to
the interface (`IPV6_BOUND_IF`, or the zone); the receiver listens dual-stack and takes media only from the control
connection's address in either family. QR links and "Add by address" read `host=[2001:db8::20]`, a zone dropped, and
a link-local address from a QR code is tried on each LAN.

Apple's peer-to-peer Wi-Fi (AWDL) is on for Luch between Apple devices with no network in common: the browse, the
resolve and the announcements carry `kDNSServiceFlagsIncludeP2P`, the TLS connections and listeners
`includePeerToPeer`, and the iOS app's browser too. `awdl` and `llw` stay "not a LAN" for the sweep; a receiver found
on `awdl0` is reached only by its link-local IPv6 address there, and only when no LAN interface gives an address as
good. Proven on loopback (`::1`, `fe80::1%lo0`: a paired, sealed mirror to the Mac's own receiver); a real AWDL link
needs a second Apple device running Luch. Android, Windows and Linux have no AWDL.

## Requirements

- macOS 14 or newer
- Swift 6 (Xcode 16 or newer, or its command line tools)
- libopus: `brew install opus`
- for the iOS app: Xcode, [XcodeGen](https://github.com/yonaskolb/XcodeGen) and CMake (`brew install xcodegen cmake`)

## Build and run

```sh
swift build -c release
./Tools/make-app.sh          # builds Luch.app next to the package
open .build/Luch.app
./Tools/make-viewer.sh       # LuchViewer.app, the receiver alone
```

macOS asks for **Screen Recording** and **Local Network** access on first use. The grants are tied to the code
signature, so an ad-hoc build needs fresh ones after every rebuild. `make-app.sh` signs with the **Developer ID
Application** identity in your keychain when there is one (hardened runtime, `Tools/Luch.entitlements`), which keeps
them; another identity, or ad hoc:

```sh
SIGN_ID="<your code-signing identity>" ./Tools/make-app.sh
SIGN_ID=- ./Tools/make-app.sh
```

Releases are signed, notarized and stapled on the owner's Mac with `./Tools/release.sh v<version>` (the zip the updater
takes and a DMG), notarized with the keychain's `Luch` notarytool profile or else MTMR's (`MTMR`, the same team);
[docs/signing.md](docs/signing.md) has what it needs once.

`swift test` runs the package's tests (over 300): the wire format, the codec grading, casting, pairing, groups, the
web receiver, and the Mac's sender mirroring to the Mac's receiver on loopback. A few of them check that the pages
the Mac shares with luch-linux (luchd's web, presenter and latency pages, GNOME's plain words) are still the same
files: they read a luch-linux checkout from `LUCH_LINUX` or next to this one (`../luch-linux`), and are skipped
without it. `Tools/sync-present.sh` copies the presenter page from the same place.

`LUCH_HOME=/some/dir` runs a test instance beside an installed app: its own state, socket and logs, nothing
announced, no receivers looked for on its own, no update checked for, no luchctl link or login item of its own.
`LUCH_UPDATE_URL=http://127.0.0.1:8000/latest.json` points the updater at a release of your own in GitHub's format
(the zip, `<zip>.sha256`); with it a test instance checks at launch and `luchctl update install` updates it where it
is, then starts it again with the same environment. `VERSION=0.5.1 ./Tools/make-app.sh` gives a build its version
(the last `v*` tag otherwise). With `LUCH_SYNTHETIC=1` as well, its groups play test frames and
silence instead of a capture (a locked screen has nothing to capture).

The receiver's modules (LuchReceive, LuchAudio, LuchReceiveUI, LuchViewer) follow `.swift-format`; `Tools/format.sh`
formats and checks them.

The control protocol is a typed model, `Sources/LuchProto/ControlProtocol.swift`, generated by
`python3 Tools/gen-protocol.py` from `docs/PROTOCOL.md` (luch-android's, copied) and the field types in
`Tools/key-types.json` (`docs/PROTOCOL-TYPES.md` says where each came from); a key it does not know survives a round
trip in `extra`. `Bylaws.swift` holds the layer rules, which `bylaws lint --skip-tests` checks (CI's rules.yml).

## The codec

The receiver's `welcome` says which decoders it has, how fast each one measured, which size it accepts
and how its screen is shaped. The sender grades the codecs both can do and picks the best trade-off:

- **HEVC** for its bitrate at the same quality (a quarter less than H.264), **H.264** for reach;
- a codec the receiver names as its fastest gets a small time credit — not a flat bonus, so at equal
  decode times HEVC still wins on bitrate;
- a decode time **measured in a real session** outranks the receiver's own benchmark (that one drains
  into an `ImageReader` and reports the decoder core, not the path to the screen), and it is remembered
  per receiver and per codec;
- the decoder's own maximum size is the last word.

**AV1.** VideoToolbox decodes AV1 in hardware on Apple silicon from M3 and A17 Pro on, but has no AV1 encoder at
all, not even on an M5 Pro (`VTCompressionSessionCreate` answers `kVTCouldNotFindVideoEncoderErr`). So this Mac
receives AV1 but cannot send it. A receiver that prefers AV1 (`video/av01`) gets HEVC, the next best, and the plan
says why: `(receiver preferred AV1; VideoToolbox has no AV1 encoder on this Mac)`. `luch hw` lists the AV1 decoder
and the missing encoder; `luch caps` lists the receiver's AV1 decoder as not sent.

**When an encoder fails.** A show has a ladder of encoders, as luchd's: the codec picked in hardware, the other
codec the receiver shows in hardware (not when the person chose the codec), and H.264 in software last (Apple has no
software HEVC encoder). One that will not open is passed over before the start. One that refuses at its first frames
or breaks in the middle of the show (the session invalidated under it, three failed frames in a row, or nothing out
for 2 s while frames go in), or makes no first frame in 3 s with the screen on and the shared window shown though
nudged three times 2 s apart (a key frame asked for, the last captured frame given again), is left for the next rung: another codec is a new `start` on the same connection
(PROTOCOL.md 4, "A start again"), the same codec only a keyframe. A rung that failed is not tried again in the
session; when none is left the show ends naming each failure. The log says each step:

```
encoder video/hevc hevc_videotoolbox broke mid-show: encode failed: -12903 (the session is no longer valid); next video/avc h264_videotoolbox
start again with video/avc 1920x1080: hevc_videotoolbox broke mid-show
viewer: start again in this session: video/hevc 1920x1080 -> video/avc 1920x1080; decoder reopened   (the receiver)
```

`LUCH_ENCODER=fail-after:N` breaks each encoder after N frames out (`fail-after:N:video/hevc` or
`:h264_videotoolbox` only that one), `refuse:video/hevc` makes one refuse to open: the ladder without a bad GPU.

`luch caps "<receiver>"` prints the grading and the plan:

```
weights: preferms=3.0,bytes=25.0,compat=15.0,ms=2.0,base=20.0,hd60=5.0,nohd60=-25.0,lowlat=5.0
  HEVC   65.0  (5.0 ms measured)  bytes+25.0 ms+30.0 1080p60+5.0 lowlat+5.0
  H.264  42.0  (11.5 ms bench)    compat+15.0 ms+17.0 1080p60+5.0 lowlat+5.0
plan: HEVC 1662x1080@60 audio=true
```

## Size and quality

Two independent knobs:

- **Size** — whose geometry wins: `source` (the Mac's own aspect), `client` (the client's screen, the
  desktop cropped), `fit` (the Mac's aspect inside the client's pixels) or `average` (half-way). On a
  20:9 phone `fit` keeps the whole desktop, without stretching and without cutting it.
- **Quality** — a preset: `auto` (exactly what the client reports), `720p`, `1080p`, `2K`, `4K`. The
  preset picks the height, the size mode picks the aspect; a decoder that cannot do 1080p60 caps the
  stream at 30 fps, and one that cannot do 4K clamps the size proportionally.

## The client's state

`welcome.hw.device` and the per-second `stats` carry the client's battery, charging state, thermal
status and thermal headroom (`PowerManager.getThermalHeadroom`: 0 cool, 1 severe throttling; hot from 0.7, or
at a thermal status of moderate or worse, the receiver's own rule). A TV on mains power sends no battery.
The receiver reports these on change only, never by polling.

Watching them is off by default: **Settings › Watch the TV's Heat** (`luchctl watch-device on`,
`luch mirror --watch-device`) turns it on. Then the start asks the TV for its 🔥 badge over the picture when it runs
hot, the menu's line says `🔋 on battery` and `the TV is hot: lower the quality`, and the presets get a
`drains the battery faster` note while the client runs on its own battery. The sender **shows** them and never
lowers the quality behind the user's back. Off, nothing of it is shown; `luchctl stats` and the line's tooltip keep
the numbers. The volume and battery next to each TV's name in the menu (`🔊 35% · 🔋 80%`) show either way;
the battery only below 100%.

Under it, **When the TV Is Hot** is Only Say So unless chosen otherwise: Lower the Bitrate (to 60%), Lower the Quality
(one preset down), 30 Frames a Second, or the bitrate and 30 fps; with **Back When It Cools** the chosen settings
come back once the TV is well under the hot line. Each change starts the session again, once per episode.

## Use

`luchctl` in a terminal: the app links it into Homebrew's `bin` and registers its Tab completion for zsh, bash and
fish at every launch (commands, each one's words, receivers' names from the app, files where a file goes; the
shells ask `luchctl __complete`). A new terminal picks it up; `luchctl completion zsh|bash|fish` prints the shell's
side by hand.

Menu bar: pick a receiver → **Mirror Screen**. While streaming, the menu starts with what is going on, the delay
and frame rate (the TV's battery, a hot TV) and **Stop Mirroring**; the numbers behind the delay (capture + encode
+ one-way network + the receiver's decode: this Mac's time, the round trip, the decoder's own number) are in that
line's tooltip. A refusal is told in plain words with what to do (`Plain.swift`, the same kinds as GNOME's).

**Settings**: **Send This Mac's Sound**, the warm picture (a slider: pulls the blue chroma down and the red up in
the NV12 plane before the encoder, weighted by luma so dark UI stays neutral — for night viewing, applied live),
**Quality** (`auto/720p/1080p/2K/4K`), **Picture Fit** (`fit/source/client/average`), **Display**, do not disturb,
**Mirror When Luch Starts**, **Start at Login**, and under Advanced **Codec** (`auto/H.264/HEVC`), **Bitrate**
(Auto: from the size, frame rate and codec, 20 Mbit/s at 1080p60 HEVC; or 10, 20, 30 Mbit/s), **Sound Bitrate**
(Auto, 64 to 192 kbit/s), **Sound Frame Size** (5, 10 or 20 ms; 20 is steadiest on Android) and, while mirroring,
**Play a Test Tone** (a short beep through the TV, to hear how late the sound is).

Without the app:

```sh
.build/debug/luchctl list
.build/debug/luchctl mirror "Living room TV"
.build/debug/luchctl mirror "S24+" --codec hevc --preset 1080p --size-mode fit
.build/debug/luchctl warmth 0.35      # 0...1, applied live
.build/debug/luchctl stats
.build/debug/luchctl stop
.build/debug/luchctl receive on    # this Mac as a receiver too; off, or no word to ask
```

`luch` is the engine without the app, useful for testing and for receivers found by address:

```sh
.build/debug/luch list
.build/debug/luch caps "Living room TV"      # graders, plan, receiver state
.build/debug/luch hw                            # what this Mac's encoders can do
.build/debug/luch mirror "Living room TV" --preset 720p --size-mode source --warm 0.3
.build/debug/luch mirror --synthetic --ip 127.0.0.1   # no capture permission needed
.build/debug/luch sound "Living room TV"               # the TV as a speaker: this Mac's sound, no picture
```

`luchctl` talks to `Luch.app` over `~/Library/Application Support/Luch/control.sock`; if the app is not
running it says so instead of opening a second session.

## Receiving on this Mac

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

## iOS

`ios/` is an app for iPhone and iPad, built from the same package (it links LuchProto and LuchReceive):

- **receiver**: announces itself as `_luch._tcp`, decodes with VideoToolbox, plays Opus or raw PCM, lays itself out
  for wide screens and foldables (a split view on iPad, the two halves on either side of a fold);
- the receiver drives the sender: the hand in the stream's toolbar turns control on; then fingers are multitouch, the
  Apple Pencil a pen (pressure, tilt, roll on the Pencil Pro, hover height on iPad Pro M2 and later, squeeze and
  double-tap), a hardware keyboard (⌘ as Ctrl to a sender that is not a Mac; held, the hand has the switch), a
  mouse or trackpad and gamepads go to the sender. Full screen with a pointer connected, the pointer is locked and
  moves the sender's by relative motion, as a mouse plugged into it; otherwise it is where it is in the picture;
- the receiver pairs as the Mac's does (a TLS port, the code shown in a card, sealed media, Allow and Deny for a
  sender that cannot pair or another computer that wants the screen);
- **sender**: a broadcast extension (ReplayKit) sends the screen to a Luch receiver; the codec is chosen by
  scoring both sides, as the Mac does, and the extension stays inside its memory cap (1280 wide, 30 fps);
- a decoder bench of its own, so its welcome prefers the codec it really decodes fastest. The bench encodes its own
  frames, so it times H.264 and HEVC; AV1 (decoded in hardware on A17 Pro, M3 and later) is timed by its first
  session, as on the Mac. Settings can choose AV1 as the codec to ask for.

```sh
cd ios
./scripts/build-opus.sh                 # libopus as Frameworks/opus.xcframework (not committed)
cp Local.xcconfig.example Local.xcconfig  # your team and profile ids (not committed)
xcodegen generate
open LuchiOS.xcodeproj
```

## Receiver side

The sender works with an unmodified receiver. A patch with client-side changes that make it better — device state in
`welcome`/`stats`, the wider overlay, the heat badge, the session lifecycle fix that makes a codec switch instant,
letterboxing and the display-mode hint — is in [`receiver/`](receiver/README.md). It was made against an earlier
luch-android, which has since taken several of these on its own.

## Test without a TV

`Tools/fakerecv.py` is the receiver's `testsend.py` in reverse: it answers hello/welcome and start/ready,
reassembles the shards, checks the header, Annex-B framing and the SPS/PPS-before-IDR rule, writes the
elementary stream and asks ffmpeg whether it decodes.

```sh
python3 Tools/fakerecv.py --seconds 20 --out .tmp/capture.h264 &
.build/debug/luch mirror --synthetic --ip 127.0.0.1 --seconds 8
```

## What works

- display mirroring with the cursor, H.264 and HEVC, a size that follows the client;
- receiving AV1 in hardware (M3 and later), H.264 and HEVC everywhere;
- codec choice by weighted grading, remembering what a real session measured;
- system audio (Opus, 20 ms frames), `OpusHead` before every IDR; raw 16-bit PCM in 5 ms frames for a receiver that
  lists `audio/pcm` before Opus or has no Opus decoder (the iOS app), or by the person's choice: Settings ▸ Sound
  Format (the default) and the receiver's own Sound Format, Auto / Opus / PCM, `luchctl audio format`; a choice the
  receiver does not play falls back to what it plays (said in the log), and a group agrees on one format;
- sound only (`luch sound`, "Sound Only (as a Speaker)" in the menu): the TV plays this Mac's sound and shows what plays;
- what plays (title, artist, album, cover, position) goes to the TV as `now_playing` during any session (below);
- VPN-safe: the control channel and both media sockets are bound to the interface the receiver was
  found on, never to the default route;
- keepalive: repeats the last access unit when the screen is still — P-frames at 2 fps, an IDR more
  slowly — so the receiver's 15 s silence timeout never fires (ScreenCaptureKit is change-driven and
  delivers ~1 fps on a still desktop);
- menu bar with receiver list, live latency, warmth, quality, size, codec, bitrate, display and login item;
- the client's battery, charging, thermal state and headroom, shown when asked for (off by default) but never acted
  on silently;
- `luchctl` over a Unix socket;
- what the TV shows, per TV in its **Screen** menu or `luchctl mirror [r] <source> [which]`, with luchd's
  words and the Mac's: `fast`/`asis` (this screen as it is), `virtual`/`extend` (a second screen),
  `speed`/`quality`/`mac` (drawn at one of the TV's modes), `monitor [n|name]` (one of several displays),
  `window [app or title]` (one window alone, fitted into the TV's shape, followed as it moves), `audio`;
- input from the TV (PROTOCOL.md 4i): a keyboard, mouse or touch screen on the receiver drives this Mac
  (keys by position, the Mac's own layout makes the characters; a finger is the pointer). "Allow TV to
  Control This Mac" in the TV's menu; the first use asks (once, always, no), then macOS asks once for
  Accessibility. "Always" is kept per TV; "Take Back Control" ends it during a session;
- pairing and encryption (below): TLS to the receiver, its certificate pinned, every frame sealed;
- receiving: this Mac as a receiver too (below).

## Pairing and encryption

As luchd (PROTOCOL.md 3a, 4): a receiver that announces a TLS port (`tls=` in its TXT) is reached over TLS with
this Mac's own certificate (`sender-cert.pem`, `sender-key.pem` readable only by you, in
`~/Library/Application Support/Luch`, made once; no keychain). The first time, the TV shows a code; the app asks
for it in a small window (or `luchctl pair`, or any `luchctl` command that connects asks on the terminal); both
sides then pin each other's certificate (`paired.json`) and later connections need nothing. A paired receiver is
never reached without TLS again. Over TLS each session's frames are sealed with AES-128-GCM before they are cut
into datagrams (a 200 KB IDR takes about 25 µs on an M-series Mac), and the receiver hands over its crash and error
reports (`luchctl reports`, a notification that opens the issue to file). Older receivers keep the plain port and
are asked about on the TV each time.

```bash
luchctl pair [r] [code]      # pair now; the code may be given
luchctl paired               # receivers this Mac is paired with
luchctl forget <r>           # pair again next time (a receiver reset or reinstalled)
luchctl reports              # what receivers reported; report <n> [open|dismiss]
luchctl reports auto off     # this Mac's crashes no longer go to the developers on their own (on: again)
```

## Report a problem

"Report a Problem…" in the menu (or `luchctl report [--keep-names] [what happened…]`) asks what happened and makes
one zip in Downloads, shown in Finder: this Mac's log (the app keeps it in `~/Library/Logs/Luch/luch.log`, two
files of 1 MB, where Console.app shows it too), the logs of the paired receivers on now that can hand theirs over
(`{"t":"logs"}`; one not paired is not asked, as that would ask on its TV), `about.txt` (versions, this Mac, each
receiver's welcome, the last session's plan and stats, what you wrote) and the receivers' crash reports. "Hide
addresses and names" (on unless `--keep-names`) turns IPv4 addresses into 192.0.2.N, IPv6 into 2001:db8::N, MACs
into 02:00:00:00:00:NN and the names of this Mac, its user and the receivers into Computer, User, Receiver 1….
Nothing is sent by itself: Copy Description gives a few lines for a chat, Open an Issue a filled-in issue to attach
the file to, and in a build with a report address **Send to the Developers** (or `luchctl report --send`) sends it,
with no account, to the developers' GlitchTip as one event (what happened, `about.txt` and the last 64 KB of each
log, as hidden as the file) with its files (PROTOCOL.md 6b: the zip and what you attached with **Attach Files…** or
`--attach FILE`; the small ones inside the event, the others uploaded to luch-files next to GlitchTip once the event
is in; a file that did not go is named), then shows its number (`LUCH-` and 8 hex digits) with Copy Number. When a
paired TV starts a report and tells this Mac (6d), a notification "The TV … is reporting a problem — describe it
here" opens the same form, and what it sends carries the TV's report id, so both are under the TV's number
(`luchctl report --join <report id>` does the same from a terminal). The
address is a DSN set when building, `REPORT_DSN="https://<key>@<host>/<project>" ./Tools/make-app.sh` (Info.plist
`LuchReportDSN`; `LUCH_REPORT_DSN` in the app's environment overrides it); without one the button is not there.

### Crash reports, automatically

In a build with a report address, **Settings › Send Crash Reports Automatically** (on until you turn it off;
`luchctl reports auto [on|off]`) sends, with no account and nothing to press, one event to the same GlitchTip for:

- a crash of the app: macOS's own report of it (`~/Library/Logs/DiagnosticReports/LuchApp-….ips`, with the frames
  symbolized) on the next launch, or when there is none the app's own record: signal handlers (SIGSEGV, SIGBUS,
  SIGILL, SIGABRT, SIGFPE, SIGTRAP, which a failed Swift check raises) and the uncaught Objective-C exception
  handler write the signal, the crashing thread's return addresses and the images they are in to a file opened at
  launch (`~/Library/Application Support/Luch/crashes`), then let the crash go on to macOS as before;
- an exception AppKit caught and went on after;
- a failure that ended a session or a feature: a session that would not start or stopped by itself, the screen
  switch, the encoder, this Mac's sound encoding, the display mirroring, Receive on This Mac (its start, its sound,
  its announcement, what it told the menu), the web receiver, a group, a presentation, the local server, Start at
  Login. Not what the person or the TV decided: a cancel, a refusal, a wrong code, a busy TV, Stop.

What an event holds: the kind (crash, exception, error) and the part of the app, what failed in words, the frames
(function, image, offset, source file name and line when macOS has them) and the images' UUIDs, the app's version
and build, the macOS version, the architecture and the Mac's model identifier (`Mac15,3`). What it never holds:
logs, the person's or the computer's name, receivers' and senders' names (they are often people's names), user
names in paths (`/Users/<user>`), disk names, IP and MAC addresses, host names, e-mail addresses, file names in
messages, and none of the identifiers of macOS's report (incident, crash reporter key, device ids) nor its other
threads. The same failure (its kind, message with the numbers taken out, and first three frames) goes at most once
an hour, and at most 30 events a day in all; a crash not sent for lack of a network is tried on the next launch.
Sending runs on a queue of its own with a 15 s timeout, so a failure never waits for it. A test instance
(`LUCH_HOME`) sends nothing unless `LUCH_REPORT_DSN` is set for it.

## Not yet

- gamepads from the TV: a virtual one needs a DriverKit HID driver (`com.apple.developer.hid.virtual.device`);
- a stylus's pressure: the stylus is the pointer, as a finger;
- a page for old TV browsers: this repository's earlier web receiver also served, over plain HTTP, a page that needs
  only MediaSource (it repackages H.264 into fragmented MP4 itself), sealed its messages with a key from a pairing
  code and showed a QR code; it is in the history before the merge (`Sources/LuchWeb`) and not yet carried over to
  the web receiver above, which needs WebCodecs and HTTPS;

## Numbers

Apple M4 Max → Samsung S24+ over Wi-Fi, HEVC 1662×1080@60: capture + encode + send **2–5 ms**,
56–58 fps, RTT 7–10 ms, the receiver decodes in **5–11 ms**. H.264 on the same phone decodes in
**75–85 ms** live — its own benchmark says 12.7 ms, because the benchmark measures the decoder core
rather than the path to the screen. That is why the sender prefers HEVC here and why a measured decode
time outranks the benchmark.

The display adds up to a frame period on top, and is not counted: a 60 Hz panel adds about 8 ms on
average.

## Notes

- 5 ms Opus frames crackle on Android: the receiver's `AudioTrack` buffer is about four frames (20 ms),
  so Wi-Fi jitter cuts them up. 20 ms frames (50 packets per second) measured best; `--frame-ms` switches
  it at runtime, and the menu's **Sound Frame Size** keeps the choice between launches.
- VideoToolbox does not always attach `kCMSampleAttachmentKey_NotSync`, so the IDR flag is taken from
  the bitstream (NAL type 5), and the parameter sets it puts in the format description are stamped in
  front of every IDR — the receiver configures its decoder without `csd-0`.
- The warm filter walks the chroma plane once per frame: well under a millisecond at 1080p, no Core
  Image and no extra buffer.

## Casting

Besides mirroring, the Mac can hand a receiver things to play or show by itself, in their own quality
(luch-android PROTOCOL.md 4b-4g), exactly as the Linux sender does:

```sh
luchctl cast film.mkv film.en.srt          # the TV plays the file itself; a 4K file in 4K whatever this screen is
luchctl cast ~/Pictures/*.jpg              # photos, left/right on the remote
luchctl cast report.pdf                    # a PDF page by page; text too (cupsfilter), office files with LibreOffice
luchctl cast https://youtu.be/<id>         # opens in the TV's own YouTube app
luchctl cast https://example.com/v.m3u8    # the TV fetches the link; --relay passes it through this Mac
luchctl media pause                        # play | pause | toggle | seek 1:30 | skip -10 | rate 1.5 | audio a2 | sub s0
luchctl volume 3 | page next | sleep | stop-cast
luchctl browser install                    # lets the Luch browser extension reach the app (Luch.app does it at each launch)
```

Luch.app serves cast files on TCP port 47810 to that receiver only (a random token per file); macOS asks to let the
app accept incoming connections the first time. While mirroring, the TV remote's media keys (play/pause, next,
previous) are passed on as the Mac's own media keys, so Music, Spotify or a browser's video obey them; macOS asks
for Accessibility access for that once.

What plays comes from MediaRemote, the source of Control Center's player. Since macOS 15.4 it answers only Apple's
own processes and returns nothing to other apps, so a small library (`libLuchNowPlaying.dylib`, in the app's
Frameworks) is loaded into the system `/usr/bin/perl`, which is one of them, and reports changes as JSON lines; the
open mediaremote-adapter does the same. If Apple closes that too, the TV simply shows no title.

**From Finder.** Select photos, videos, music, a PDF or an office file, then right-click → *Quick Actions* (or
*Services*) → **Show on TV with Luch**; a PDF or a presentation also has **Present on TV with Luch**, which opens the
presenter view. Several photos are one slideshow. With one TV it goes there at once; with several, a short menu
under the pointer asks which. Files dropped on the menu bar icon do the same (a presentation dropped there can be
shown or presented). These are the app's Services (`NSServices` in Info.plist, written by `Tools/make-app.sh`); macOS
lists them once Luch.app has run from its place, and `/System/Library/CoreServices/pbs -update` makes it look again.
If they are not in the menu, turn them on in System Settings → Keyboard → Keyboard Shortcuts → Services → Files and
Folders.

## Presenting

`luchctl present [r] talk.pptx` (or *Present…* in a TV's menu) shows a PDF or a presentation on the TV and opens the
presenter view in the browser: the current and next slide, the speaker notes, a timer. The mouse over the slide is
the TV's laser pointer, dragging draws, a clicker or the arrow keys turn the slides; the TV draws pointer and ink
itself (PROTOCOL.md 4h). It is luchd's own page (luch-linux's `luchd/src/present.html`, `present.js`; `Tools/sync-present.sh`
copies them), served on 127.0.0.1 only; slides are drawn with PDFKit. Notes come from the `.pptx`/`.odp` itself, or a
PDF's `.pdfpc` file or sticky notes. `luchctl blank [r] on|off` (*Black Screen* in the menu) blacks out the TV, also
while mirroring.

`luchctl quiet ask|on|off` (*Do Not Disturb While Presenting*): macOS has no API for Focus, so the app makes two
shortcuts with Shortcuts' Set Focus action, *Luch Quiet On* and *Luch Quiet Off*, and Shortcuts asks to add them the
first time; `ask` asks once while the app runs. A Focus already on is left alone when macOS lets the app read
`~/Library/DoNotDisturb/DB/Assertions.json` (Full Disk Access on some versions). While mirroring, macOS itself hides
notifications unless *Allow notifications when mirroring or sharing the display* is on.

## In step, sound modes, the latency lab

Several receivers can play one capture in step (PROTOCOL.md 4k), as luchd's groups: "Play on Several TVs…" in the
menu (This Screen on All TVs, Music in Every Room, or Screen Here, Sound There; every TV ticked, the timing under
More options), or the Linux luchctl's words. While it plays, the menu says how far behind the screen the TVs are,
lists them with Remove, has Add for the others and Calibrate with Microphone; one that joins starts at the next
keyframe at the group's delay, and the last one out ends the group. One capture and one encode; every member gets the streams of its role on its own
sockets, with the playout delay D in each packet, chosen from what the members report by the same policy as luchd's
(the same test vectors, `SyncTests`). The receivers' clock requests are answered on the media sockets.

```sh
luchctl group watch "Living room TV" Kitchen Den --source audio   # this Mac's sound on three speakers, one delay
luchctl group interactive "Living room TV" Kitchen=audio          # the picture as fast as alone, the sound waits
luchctl group add Den                      # one more while it plays (role: the group's default), or Den=audio
luchctl group remove Kitchen               # one out, the others play on
luchctl offset Kitchen 40                  # its own correction (positive = later), kept per output route
luchctl stats                              # also D and each member's need, route and correction
luchctl audio "Living room TV" sync        # auto | on | off | sync: the sound of the next session
luchctl audio format pcm "Living room TV"  # auto | opus | pcm | default: its sound's format; no receiver: the default
luchctl latency on                         # the lab's page opens here, the TV draws its pattern (luch-linux's docs/latency-lab.md)
luchctl latency analyze clip.mov           # runs luch-latency (from luch-linux: cargo install --path luch-latency; brew install ffmpeg)
```

The TV's menu has its sound mode and Sound Format, Add to / Remove from Several TVs and, in a group, a Timing slider for its
correction; the latency lab is under Settings ▸ Advanced.

### This Mac in step

Left alone, this Mac's own speakers would play the sound at once and run ahead of every TV by D. **This Mac Plays in
Step** (in the group's menu and the Play on Several TVs dialog; on unless turned off; `luchctl group mac on|off`)
makes them one more member: a Core Audio process tap on the default output's first stream takes the sound of every
other app there and mutes it while it is read (`CATapDescription`, `muteBehavior` muted when tapped), and a private
aggregate device of that tap and the same output plays it back through a delay line, so that what was captured at t
reaches the air at t + D + this Mac's own correction, as every receiver's does at pts + D + its own. Luch's own process
is left out of the tap (the delayed sound, the calibration's sweeps and Receive on This Mac play as they are); nothing
is installed, no virtual device appears, and the moment the reading stops (the group ends, the toggle goes off, the
app quits or crashes) macOS plays the sound directly again.

- Where it plays: from the time Core Audio stamps a cycle's output, plus the device's and its stream's latency (15.6 ms
  on a MacBook Pro's speakers), to the air. Its need (that latency and the cycle, about 42 ms on the same speakers)
  joins the receivers' when D is chosen, so slow headphones raise D for everyone; a need beyond 500 ms (AirPlay) is not
  waited for, and the Mac then plays late of the others.
- Its correction (`luchctl offset mac <ms>`, the Timing slider under the toggle) is kept per output device, as a
  receiver's is per route; Calibrate with Microphone times it with the TVs (it answers the probe as a receiver does) and
  sets it with theirs.
- What was measured on a MacBook Pro (M5 Pro, its own speakers and microphone): a sweep an app plays reached the air
  15.7 ms after it was scheduled without this, and D + 0.7 ms with it (150.7 ms at D = 150; 190.7 ms with a +40 ms
  correction; 300.7 ms in a group whose slowest receiver needed 300 ms); the original was gone (no second arrival
  above the noise). The calibration found this Mac heard 0.0 ms after it said it played. ScreenCaptureKit hears the
  tapped apps as before, at the same level, so what the TVs get does not change; the tap stamps the same sound 0.7 ms
  after ScreenCaptureKit does.
- It needs macOS 14.2 or newer and the System Audio Recording permission (System Settings › Privacy & Security ›
  Screen & System Audio Recording; `NSAudioCaptureUsageDescription`). On an older macOS, or when the tap cannot be
  made, the Mac plays at once as before and the group's menu says why; a tap that hands over only silence while the
  capture hears sound (no permission) is let go after a few seconds, with the same note.
- Only the sound waits: the picture on this Mac's own screen is the source and cannot be delayed.
- An app that plays to another output than the default one is not touched. Command-line tools (`afplay`, `say`) are
  not applications to ScreenCaptureKit and never reach the TVs; the tap has them, so in a group this Mac plays them in
  step and the TVs do not.

```sh
luchctl group mac              # how this Mac plays: in step on which output, how late, its need and correction
luchctl group mac off          # at once again (kept: the next group too); on: in step again
luchctl offset mac 12          # this Mac's own correction for the output it plays to now
```

## Finding and waking receivers

When Bonjour finds nothing (hotel Wi-Fi, a VPN, a mesh that drops multicast), the Mac climbs the same ladder as luchd
(luch-android PROTOCOL.md 1): a sweep of every address of each LAN interface (never utun, ipsec or a VM bridge), then
Bluetooth LE; on request also the TV saying its address by sound (microphone) and its QR code (camera). Microphone,
camera and Bluetooth are asked for only when that way is used. The menu has Find Receivers and Add Receiver; TVs
connected to before stay in it while they are off, with Wake.

```sh
luchctl find                                # all ways, what is tried as it goes; `find scan,ble` just those
luchctl add 'luch://connect?host=…&t=…'     # the TV's QR link, or its address: luchctl add 192.168.1.20
luchctl known                               # receivers talked to before, on or off, and how each wakes
luchctl wake 'Living room TV'               # Wake-on-LAN; the remote's Bluetooth signal through another Luch device
luchctl wake 'Living room TV' learn         # with the TV off, press its remote's power key near the Mac
luchctl info | id | refresh
```

macOS lets no app advertise manufacturer data (CoreBluetooth sends only a name and service UUIDs, and IOBluetooth's
HCI calls do nothing since the stack moved into bluetoothd), so the Mac can learn the remote's signal but not send
it: a Luch receiver or phone that is on and lists `ble_wake` in its welcome sends it for the Mac.

### Connecting directly

When the Mac and the TV share no network that lets them talk (a hotel's Wi-Fi that keeps devices apart), a receiver
heard over Bluetooth with a PSM in its card is asked for its Wi-Fi Direct network: the Mac opens an L2CAP channel to
it, runs the receiver's TLS control protocol over it (pin, pairing code, the person's Allow on the TV), and joins
the network it answers with as an ordinary Wi-Fi network; the receiver is then listed at its address there, and
mirror, cast and the rest work as on any LAN. It is the last way of `find all` and `find direct`, never automatic:
the Mac asks first, as it leaves its Wi-Fi ("Connect directly to <TV>? This Mac leaves '<network>' while showing,
and comes back after."), and goes back when showing ends, after 2.5 minutes of nothing shown, or on `direct off`.
Ethernet keeps its internet meanwhile. Wi-Fi names are Location data on macOS 14+: Location is asked for the first
time it is used; without it the Mac cannot tell which network it left, and macOS's auto-join picks where to go back.

```sh
luchctl direct                              # the nearest receiver heard offering it; asks on the terminal first
luchctl direct 'Living room TV'             # or by name or card id; `luchctl find` lists them ("direct possible")
luchctl direct off                          # leave its network now and go back
```

## TVs without Luch and the web receiver

Chromecasts and Google TVs (mDNS `_googlecast._tcp`, Google Cast on port 8009), DLNA/UPnP renderers (SSDP, on
nearly every smart TV), Miracast sinks on the network (MS-MICE, `_display._tcp`) and AirPlay screens
(`_airplay._tcp`) are listed next to the Luch receivers, one row per TV (a TV with Luch keeps its Luch row), each with
the icon of the way it is reached; `luchctl list` shows it (luch, cast, dlna, miracast, airplay). `cast`, `media`,
`volume` and `stop-cast` work for the TVs that play files as in luch-linux's docs/other-tvs.md. The file server
answers what they ask for: DLNA's content features, CORS for a Chromecast's page, SubRip as WebVTT.

**Mirror Screen** (and `luchctl mirror <tv>`) works on them too, in luchd's order: Luch, then Cast Streaming (the way
Chrome mirrors a tab: ~130-250 ms at a 100 ms delay, Settings ▸ Cast Mirroring Delay or `LUCH_CAST_DELAY_MS`), then
Miracast over MS-MICE, then AirPlay, which macOS mirrors itself. A way picked under "Other ways…" goes first.
[docs/other-tvs.md](docs/other-tvs.md) says how each works, why AirPlay is the system's, and what is left to try on real
TVs.

Any browser with WebCodecs (a TV's will do) can watch this screen: open `https://<this Mac>:47801/` (Web Receiver in
the menu has the address; the certificate is this Mac's own, so the browser asks once). A new browser shows a 4-digit
code and the Mac asks whether to let it in, showing the same code; an allowed one keeps a cookie and is not asked
again. `luchctl web` lists the allowed browsers and the one waiting, `luchctl web allow|deny <code>` answers it,
`luchctl web forget <n>` forgets one.
