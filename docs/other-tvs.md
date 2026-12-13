# This screen on TVs without Luch (macOS)

Luch.app shows this Mac's screen on a TV that has no Luch app, the way luchd does on Linux (luch-linux
`docs/other-tvs.md`, `docs/miracast.md`, `docs/airplay.md`). Each TV is one row in the menu with the icon of the way it
is reached (LuchWays); "Other ways…" picks another one by hand.

## The route per way

| Way | Found by | How the screen goes | Why this way |
|---|---|---|---|
| Luch | `_luch._tcp` | Luch's own (Engine) | 15-40 ms, everything else too |
| Google Cast | `_googlecast._tcp` | **Cast Streaming**, ours (`LuchTV/CastStream/`) | on every Chromecast and Google TV; ~130-250 ms at a 100 ms delay |
| Miracast | `_display._tcp` | **MS-MICE**, ours (`LuchTV/Miracast/`) | macOS has no Wi-Fi Direct API: MICE, over the normal network, is the only Miracast a Mac can do |
| AirPlay | `_airplay._tcp` | **AirPlay 2 with HomeKit pairing**, ours (`LuchTV/AirPlay/`); the system's own mirroring as the second way (`SystemAirPlay.swift`) | see below |
| The TV's browser | a `web-` row | the web receiver | nothing to install |
| DLNA | SSDP | never | a live MPEG-TS "video" plays seconds late |

`Mirror Screen` on a row takes the first of Luch, Cast, Miracast, AirPlay that the TV has (`pickMirror`, luchd's
`tv::RANKING`), or the way picked under "Other ways…" when it can show the screen. Media keeps its own order, the one
luchd and luch-win have (`pickMedia`, `Entry.mediaRank`): Luch, Cast, AirPlay paired the HomeKit way, DLNA, and an
old-way AirPlay TV last (luchd's `media_last`), passing by a way that does not play what is cast (Miracast, an AirPlay
speaker); a Miracast sink plays no files from here, so its row offers the screen only. A paired AirPlay TV goes ahead
of DLNA because its play queue tells what plays and when it ends; the old way's `/play` tells nothing, DLNA does. What
a row offers (Show File…, a link, photos and PDFs; its badges and line) comes from what its device's ways do
(`TVOffer`, `Entry.can`), not their kinds. `luchctl mirror <tv>` goes the same way (`--system` for macOS's own AirPlay
mirroring).

**Albums, slideshows and PDFs** (`Album.swift`, `PDFPages.swift`, as luchd's and luch-win's `album.rs`): several
photos go to every way that shows pictures, one at a time: DLNA and Google Cast by each picture's link (DLNA: one
`SetAVTransportURI` and `Play` each; Cast: one LOAD each in the same app session), AirPlay as stills (paired: I_PCM;
the old way: VideoToolbox, below). They turn on `media_cmd` `next`, `prev`, `photo_index` (`index`) and `luchctl
page`, and every state says `photos` and `photo_index`. `interval` (at least 2 s) makes a slideshow that turns by
itself, the last to the first; `pause`, `play` and `toggle` hold it, a turn by hand starts the wait again. A PDF goes
as pictures of its pages: drawn by PDFKit 1920 px wide as JPEGs, the page shown now and the next one made as they come,
served like any photo; the cast answers `doc`. The TV's menu has Previous/Next (Page or Photo) and the slideshow's
pause.

## AirPlay: ours first, the system's second

Ported from luchd's `airplay/` (tvpipe's sender spec, the "HAP profile"), so the Mac does what Linux does:

- **Pairing** (`HAP.swift`, `SRP.swift`, `BigUInt.swift`, `AirPlayLink.swift`): CryptoKit's Curve25519, Ed25519,
  ChaCha20-Poly1305 and HKDF; SRP-6a (RFC 5054's 3072-bit group, SHA-512) on our own big integers with Montgomery
  multiplication, as CryptoKit has none. In order: a kept pairing (pair-verify), transient pair-setup (`X-Apple-HKP` 4,
  or 3 for another maker's TV), the code the TV shows after `/pair-pin-start`, or its AirPlay password. A pairing made
  with a code or password is kept in `airplay.json` in Luch's support folder (0600); one the TV forgot is dropped and
  the TV asked again. A device whose Home allows only its own people (TXT `acl` 1) or that refuses (403) is told
  apart, with what to change.
- **Mirroring** (`AirPlayMirror.swift`, `AirPlayScreen.swift`, `AirPlaySound.swift`): a `MirrorLink` fed by
  `TVMirror` from the same capture and VideoToolbox encoder as Cast and Miracast. H.264 at the TV's canvas (its
  `/info` `displays`), HEVC only with Settings ▸ AirPlay Mirroring in HEVC and feature 42. Sound: the capture's 48 kHz
  resampled to 44.1 kHz (AVAudioConverter), as verbatim ALAC (or PCM where the TV takes only that). Latency profiles
  low 40/50, normal 75/85, wireless 100/170 (Wi-Fi), LG 300/300 (`LUCH_AIRPLAY_LATENCY`). A TV that refuses the usual
  order (400, 405, 406, 415, 455, 501) gets the session's keys with the sound's SETUP and RECORD after the streams.
  Keyframes when the TV asks, heartbeats, `/feedback`, TEARDOWN with an empty dictionary.
- **Speakers** (`AirPlaySpeaker.swift`): a HomePod or AirPlay 2 speaker plays this Mac's sound alone, a realtime PCM
  stream 500 ms behind (`LUCH_AIRPLAY_DELAY_MS`), resends answered, our clock followed by the speaker.
- **Links and photos** (`AirPlayPlay.swift`): the play queue (feature 49), AirPlay 1's `/play` where the queue is
  refused, JPEGs by `/photo`; any other picture, or a TV without `/photo`, as a still: one H.264 IDR of `I_PCM`
  macroblocks made here (no encoder), over a mirroring session.
- **Links to the old way** (XGIMI's projectors, `AppleTV3,2`, features 0 and 14 without HomeKit pairing): videos and
  links by AirPlay 1's `POST /play` (a binary plist) on its `_airplay._tcp` port (7000), unpaired, then `/rate`,
  `/scrub`, `/stop` (luch-win 4697b0f, shown live on a MoGo 4, 2026-12-06). Its `/playback-info` says only
  `readyToPlay` 0, so the state and position are what was asked (pause, seek, play) and its end is not seen: the row
  plays until stopped.
- **Photos to the old way** (`FairPlay.swift`, `AirPlayRawPairing.swift`, `AirPlayStills.swift`; luch-win's
  `fairplay.rs`, `still.rs`): on the RTSP of its `_raop._tcp` port (XGIMI's 7001, noted by `AirPlayDNS.raopBrowser`),
  the raw pairing where `ft` has bit 27, FairPlay SAP's `fp-setup` (m1-m4), our key wrapped in `ekey` with `eiv` and
  `et` 32 at the session's root; a mirroring session with the RTSP and events plain, no sound, the frames under one
  AES-128-CTR keystream. Each picture is one IDR made by VideoToolbox (no SEI, an SPS without reordering; I_PCM is more
  than XGIMI's decoder takes), as two IDRs whose `idr_pic_id`s take turns, three in a row, again on a keyframe ask and
  every 10 s. A TV that also has Google Cast is woken through it first (its screensaver ends a picture at once) and,
  when it still ends one within 4 s, woken and shown it again once.

The menu of an AirPlay row: **Mirror with Luch (AirPlay)** (the default for a TV that pairs the HomeKit way), **Mirror
with macOS…** (AVFoundation's `AVOutputContext.sharedSystemScreenContext`, found at run time; Displays settings when it
is not there), and **Sound Only**. The system's way stays because it reaches what ours cannot: a TV that mirrors only
with FairPlay (Apple TV 3, Roku, receiver apps) gets it alone, its tooltip saying why. It also draws the desktop at the
TV's mode and does HDR. A speaker's row offers Sound Only.

Not in the Mac app: AirPlay 1 (RAOP) speakers, whose sound wants FairPlay or an AirPort's RSA (luchd has RAOP);
HLS track choice and tvOS's `unhandledURL` requests; AirPlay speakers in Luch's in-step groups (the group's speaker
slot is the Mac's own; luchd's `group.rs` is the reference).

Rows: `_airplay._tcp` with the screen bit (7) or HomeKit-paired sound (9), not an AirPort, and not this Mac's own
AirPlay Receiver. A HomePod announces the screen bit; its model (`AudioAccessory`) makes it a speaker. An
announcement without `deviceid` (XGIMI's, AirPlay 1 receiver apps) goes by its address (`airplay:at-<address>`, luch-win
c698674), so it joins the TV's Cast and DLNA ways in one row; the system's mirroring finds it by its name. `_raop._tcp`
is followed only for the old way's RTSP port and feature bits (no rows of its own), so such a row is not renamed by its
MAC as on Windows and Linux.

## Speakers: Cast, Cast groups, DLNA

Rows under **Speakers**, after the TVs (`LiveSound.swift`, as luchd's `tv/live.rs`):

- A Google Cast device without video out (`ca` bit 1 clear) is a speaker (`screen` false, can `audio` and `volume`);
  one whose model is `Google Cast Group` is a speaker group, announced as its own `_googlecast` entry at its leader's
  address on its own port: always a row of its own, never a way to the device it comes from.
- A DLNA renderer is asked ConnectionManager's `GetProtocolInfo` when found: one that lists sound and nothing to look
  at is a speaker (it also plays music files). A renderer that does not answer later keeps what it said before.
- **Play This Computer's Sound** (with "about 3 s behind" where it is seconds): a Cast speaker through Cast
  Streaming's audio app (`85CDB22F`, about 0.3 s); one without it (NOT_FOUND, or it takes no sound offered: only
  these fall back, remembered per speaker, which then says 3 s), and every speaker group, through the Default Media
  Receiver: a `LIVE` LOAD (`metadataType` 3) of a live HTTP stream from the FileServer, AAC in ADTS frames
  (AudioToolbox), WAV where no AAC encoder exists. A DLNA renderer gets the same stream by SetAVTransportURI in the
  first it lists of LPCM (`audio/L16;rate=48000;channels=2`, big-endian, no encoding; also when it lists nothing,
  `*` or `audio/*`), WAV, AAC/ADTS (its own MIME spelling); one that lists only MP3 is told so. DIDL `res` with
  `DLNA.ORG_PN`, `OP=00`, streaming transfer; the answer has no length and no ranges (a later start is 416). Each
  fetch gets the sound from when it connects, one that falls behind loses what it missed (512 pieces kept). Stop
  ends the stream (every fetch ends, the link is gone) and stops the speaker; a speaker stopped there (Home, another
  app) ends it here. Stopped while the speaker was still taking the link: it is stopped again, not left on a dead link.
- Volume (the row's menu, `luchctl volume`) is the speaker's own: Cast receiver volume, RenderingControl; also a
  Cast or DLNA TV's while it plays this Mac's sound. The menu shows the level and mute last set from here.
- A DLNA speaker's row offers sound files only (Play Sound File…), no links. A Cast speaker once fallen back goes
  straight to the stream after that. A live link outlives other sessions ending at the same address (`forget`);
  a speaker that stops reading (paused) keeps its fetch, losing what it missed, until the stream ends or a minute
  passes without a byte taken. A failed or stopped live LOAD stops the receiver app.
- The local API's `receivers` says `screen: false`, `sound_ms` (300 or 3000) and `group: true` for a Cast group.
- Several speakers at once: each row is its own session (one sound session at a time in the app, as mirroring); one
  stream to several DLNA renderers in step is not possible over plain UPnP AV (no shared clock). A Cast speaker
  group is how Cast plays in step.

## Cast Streaming

The way Chrome mirrors a tab, ported from luchd's `tv/cast_stream/` (`LuchTV/CastStream/`):

1. CASTV2 (the existing `CastV2.Channel`, TLS through Network.framework): LAUNCH the mirroring receiver `0F5096E8`
   with `"supportedAppTypes":["WEB"]` (sound only: `85CDB22F`), connect to its transport, and OFFER on
   `urn:x-cast:com.google.cast.webrtc` every stream the Mac could send: H.264, then HEVC where the Mac encodes it in
   hardware, Opus, then AAC. Each has its own SSRC, AES key and IV mask, `targetDelay` and the
   `adaptive_playout_delay` extension. The ANSWER gives the UDP port, the streams taken and the TV's limits: the
   picture is fitted to `maxDimensions`, the bit rate capped at `maxBitRate`, the delay at `maxDelay`.
2. The picture comes from the same ScreenCaptureKit capture and VideoToolbox encoder as a Luch receiver's, with Luch's
   low-latency settings (real time, no reordering, the low-delay VUI), at the screen's shape within 1920x1080, 60 fps,
   at most 12 Mbit/s (`TVMirror`).
3. Each frame is encrypted (AES-128-CTR, CommonCrypto's AES on counter blocks made here: the counter from the mask
   with the frame id at bytes 8..12, carried through all 128 bits), cut into packets of at most 1472 bytes with the RTP
   header (payload type 96 video, 127 sound) and Cast's header, and sent from a UDP socket bound to the interface the
   TV was found on (past a VPN), marked CS5, in bursts of 16.
4. RTCP: a Sender Report every 500 ms (and one before the first frame); Receiver Reports give the round trip. Cast
   feedback ACKs frames (also through CST2) and NACKs packets or whole frames, sent again unless sent within the last
   round trip; a PLI asks the encoder for a key frame unless one is in flight. At most 120 frames unacknowledged, video
   no more than `clamp(2 * rtt, 81.7 ms, 2/3 * delay)` in flight: past that a frame is dropped, a key frame asked for
   and deltas wait for it. The newest frame's last packet goes again when nothing comes back (a kickstart).
5. Sound: Opus in 5 ms frames when the TV takes it. A TV without Opus gets AAC-LC, 48 kHz stereo at 128 kbit/s, from
   AudioToolbox's encoder, each frame with an ADTS header; each frame is stamped with the capture time of its sound
   (the encoder's priming taken off). AAC costs ~43 ms before a frame is ready: below a delay of ~50 ms its sound may
   come late.
6. The delay: 100 ms to start (what castctl found Chromecasts keep up with). Settings ▸ Cast Mirroring Delay (30, 60,
   100, 200, 400 ms) sets it, for a running session too from its next frame (the adaptive-latency extension);
   `LUCH_CAST_DELAY_MS` in Luch.app's environment overrides it (1..5000).
7. The end: Stop Mirroring closes the app on the TV; the TV's Home or Back, another phone's cast (shown as "shows
   something else now") or a silent connection end the show and the menu says why.

The menu's line while it runs: `delay 100 ms (TV n ms) · rtt n ms · resent n · dropped n`.

## Miracast over MS-MICE

Ported from luchd's `tv/wfd/` (`LuchTV/Miracast/`). A Mac has no Wi-Fi Direct API, so only sinks that announce
`_display._tcp` on the home network are found (Windows' "Miracast over infrastructure": many Samsung and LG TVs,
Microsoft's adapters; most other TVs do Miracast over Wi-Fi Direct only and are not listed). Not even a search over
Wi-Fi Direct is possible: CoreWLAN reads Wi-Fi scan results (a TV's own group shows as a `DIRECT-…` network) and can
join a group already formed as an ordinary network with its passphrase (as Luch's direct connection does,
`LuchFind/WiFi.swift`, PROTOCOL.md 4m), but there is no public API for P2P device discovery, group negotiation or WPS
provisioning, which a Miracast sink needs before it has a group. The parity tests list Miracast over Wi-Fi Direct as
`not_supported` on the Mac for this reason.

1. MS-MICE: TCP 7250 to the sink, SOURCE_READY with our RTSP port and a friendly name (the Mac's computer name);
   the sink connects back from its own address (other addresses are refused). The TV asks once to allow this Mac.
2. WFD RTSP M1-M16, luchd's quirk table (Samsung, LG, Roku, Microsoft): H.264 Constrained Baseline at the sink's best
   mode up to 1080p60, H.265 only where it gives a bigger picture (4K); LPCM 48 kHz stereo when the sink plays it.
   The mode is the biggest at 60 fps when that is 720p or more, otherwise the biggest from 30 to 60 fps (a sink with
   1080p30 but only 640x480 at 60 gets 1080p30; 720p60 still wins over 1080p30), as luchd's `proto::choose`; the
   capture and the encoder run at the mode's rate.
   M16 keep-alives every 20 s (none for sinks that refuse them).
3. MPEG-TS per WFD Annex D over RTP/UDP, one clock for picture, sound and PCR, paced in bursts. The sink stalls on a
   still screen, so the last captured picture is encoded again at the agreed rate (`wantsConstantRate`): on each
   tick of a timer at the mode's rate once none was captured for 1.5 frames' time and none came since the last tick
   (`TVMirror.StillRepeat`): the full rate on a still screen, no doubled frames on a moving one.
   `LUCH_WFD_LEAD_MS` and `LUCH_WFD_FLOOR_KBPS` tune the lead and the minimum rate as on Linux.
4. **A TV set to ask for a PIN** closes the plain invitation; Luch then takes MS-MICE's secure way (3.2.5.4), as
   luchd does: SESSION_REQUEST with both security options, a DTLS 1.2 handshake carried in SECURITY_HANDSHAKE
   messages, the PIN the TV shows typed in Luch's "Pair with …" window and proved with PIN_CHALLENGE/PIN_RESPONSE
   (the TV's own proof checked too), then SOURCE_READY and every later MICE message sealed. macOS's own DTLS runs only
   over its UDP sockets, so `DTLS.swift` is our own client, ported from luchd's `dtls.rs` on CryptoKit: ECDHE P-256,
   ECDSA or RSA (PKCS #1, PSS; Security.framework) for the TV's key exchange, AES-128-GCM records, the TLS 1.2 PRF,
   the cookie round, fragment reassembly and a certificate request answered with a self-signed P-256 certificate.
   Neither certificate is trusted; the PIN is what proves the TV. The TV is remembered as asking for a PIN until Luch
   quits, so the next Mirror asks at once. A wrong PIN ends that try; mirroring again gets a new one. As on Linux, the
   stream itself is not encrypted (the spec does not say how the DTLS key protects RTP).

## Tested without hardware

- `CastStreamTests`: AES-CTR against NIST SP 800-38A F.5.1 and a 128-bit carry; OFFER and ANSWER as Open Screen
  parses them; RTP and RTCP against Open Screen's test bytes (`rtp_packet_parser_unittest.cc`,
  `compound_rtcp_parser_unittest.cc`); the sender's rules (ids, references, capture timestamps, NACKs within a round
  trip, PLIs, dropping and waiting for a key frame, sound filling the delay, reports, kickstarts, a new delay); AAC
  frames with ADTS headers 1024 samples apart.
- `CastMirrorTests`, against the fake Chromecast's mirroring receiver (`FakeCastMirror.swift`, luchd's
  `fake_cast.rs`): the launch as Chrome's, the OFFER answered with limits, 30 frames and 20 sound frames received on
  loopback UDP, decrypted and put together with their ids, references, key flags, timestamps and payload types;
  Sender Reports answered and the round trip measured; a PLI turned into a key frame; a new delay on the next frame; a
  lost packet NACKed and sent again; a TV without Opus getting AAC; sound only on the audio receiver; a refused offer;
  the end on the TV (Home, another app); the mirroring order and a picked way; AirPlay rows and speakers.
- `MiceTests`, `WFDTests`, `TSTests`, `MiracastSessionTests` (`FakeMiceSink.swift`, luchd's fake sink): MS-MICE
  messages byte for byte against the spec's examples; the Samsung, LG, Roku, Microsoft and 4K M3 answers; the TS
  format; whole sessions on loopback (start to stop, an older sink's shorter M3, keep-alives refused or not sent, the
  sink ending or stopping it, pause and play, one that never connects or cannot be reached); a PIN sink: the right
  PIN opens a sealed session that plays (with and without a certificate request), a wrong one is refused and the next
  Mirror asks at once, no PIN or not 8 digits ends it.
- `DTLSTests`: the PRF against its known vector, a whole handshake with a cookie round and a fragmented certificate
  request against the test server (`DTLSServer.swift`, luchd's), sealed messages both ways, tampered records and a
  forged Finished refused, a wrongly signed key exchange refused, ECDSA and RSA (PKCS #1, PSS) certificate keys.
- `TVMirroringTests`: the way Mirror Screen takes, the menu's line, the end in words, the AirPlay device matched, a
  Miracast pick kept out of file casts.
- `AirPlayCryptoTests`: big integers, SRP against RFC 5054, RFC 8439, HKDF, TLV8, the sealed channel, whole pairings.
- `AirPlayScreenTests`: tvpipe's vectors (the picture key, sealed frames, codec packet, heartbeat, sound packets,
  syncs, resends, a verbatim ALAC frame), the Annex-B packer for H.264 and HEVC, canvas, latency, volume, resampling.
- `AirPlaySessionTests`, `AirPlayPlayTests` against the fake Apple TV (`FakeAppleTV.swift`, luchd's `fake.rs`): a whole
  mirroring session (frames opened with the pairing's key, a keyframe asked, a lost sound packet resent, syncs,
  clock, volume, TEARDOWN), the media-first order, a code pairing then the kept pairing (and a forgotten one), a
  refusal, a speaker's PCM sample for sample, the play queue and its states, a JPEG by `/photo`, a still on a TV
  without `/photo` (ffmpeg decodes the I_PCM picture exactly), an old-way TV (XGIMI's, no `deviceid`) playing a link
  by `/play` on its AirPlay port with no pairing, its state told from what was asked and its silence not taken for an
  end.

## What needs a real Mac and TV

- Cast: that a real Chromecast and Google TV take the offer (H.264 High from VideoToolbox, HEVC on Google TV), play at
  100 ms and lower, and that their feedback reads as Open Screen's tests say. The AAC fallback on a TV without Opus.
- AirPlay, ours: an Apple TV (tvOS 26) and an AirPlay 2 TV (Samsung, LG) pairing transiently and with their code,
  the picture and ALAC sound in step at the canvas, the media-first order on the TV that wants it, a HomePod playing
  the sound, a link by the play queue and a photo by `/photo`; the latency against the system's. An XGIMI projector
  (MoGo, Horizon): a file and an https link by `/play` on port 7000, pause, seek, play and stop from the Mac.
- AirPlay, the system's: that `sharedSystemScreenContext` with the found device starts mirroring on this macOS (the
  call is not public); otherwise the fallback's words are what the person sees.
- Miracast: a real `_display._tcp` sink (a Samsung or LG TV with "Screen Mirroring" on the network, a Microsoft
  adapter) accepting the invitation and the RTSP connection back (the macOS firewall may ask about Luch once);
  Constrained Baseline from VideoToolbox as the sink wants it; packet pacing on Mac Wi-Fi; clock re-syncs.
  The PIN way against a real TV's DTLS stack (cipher suite, fragment sizes, whether it asks for a certificate).
  Not covered by tests: RTSP accepted only from the sink's address, re-sync after a clock jump, the rate floor.

## Real-device test plan

Mac and TVs on one network; Luch.app from this branch; Console.app filtered on `Luch` for the log.

1. **Chromecast / Google TV.** The row shows the Cast icon and the mirror badge. Mirror Screen: the menu says
   "Starting mirroring on …", "Agreeing on the picture…", then "Mirroring to … · H.264 1920x1080 · Google Cast" within
   ~2 s; the log names the codec and size taken. The menu line: `delay 100 ms`, the TV's delay, rtt under 10 ms,
   `dropped` 0. Film the Mac and the TV at 240 fps with the latency lab's flashing box: expect 130-250 ms. Again at
   60 and 30 ms (Settings ▸ Cast Mirroring Delay, while it runs): note where the TV's delay stops following and where
   `resent`/`dropped` grow or the picture stutters. Play a video with sound on the Mac: lips in step. Press Home on the
   TV: "Stopped on …". Cast YouTube from a phone while mirroring: "… shows something else now". Stop Mirroring: the TV
   back to its ambient screen.
2. **Sound only** to a Chromecast: Sound Only. To a Nest speaker (Speakers ▸ its row ▸ Play This Computer's Sound):
   about 0.3 s behind; to a Cast speaker group and a DLNA speaker (Sonos, a networked amplifier): "about 3 s behind",
   music from the Mac plays there, the volume in its menu moves the speaker's, Stop ends it, stopping it on the speaker
   (its app) says so here. Note the real delay (slo-mo), and which DLNA format it took (log: `tv: … plays this Mac's
   sound (audio/L16…)`).
3. **AirPlay**: an Apple TV and an AirPlay 2 TV (Samsung, LG). Mirror with Luch (AirPlay): "Pairing with …", a code
   window if the TV shows one (Mirror again: no code, the pairing is kept), then "Mirroring to … · H.264 1280x720 ·
   Luch (AirPlay)"; the menu line gives delay, resolution, fps and Mbit/s. Sound in step with the picture. Stop on the
   TV's remote: "Stopped on …". Mirror with macOS…: macOS starts mirroring to that TV without its own picker (Control
   Center shows it), or Displays settings opens with the words in the menu. A HomePod: Sound Only. Show File… with a
   video and a photo.
4. **Miracast**: a TV that shows up with the Miracast (MICE) icon. Mirror Screen: "Connecting to …", the TV asks to
   allow this Mac (allow it), the picture within ~5 s; the menu line gives mode and Mbit/s. Leave the screen still
   for a minute: the picture stays live. Stop from the TV's remote: "Stopped on …". With the TV's PIN on: "Pair with
   …" asks for the PIN on the TV; the right one plays, a wrong one says so and Mirror again shows a new one. If nothing connects within 30 s: allow Luch in the macOS firewall.
5. **Ways**: on a TV with Cast and Miracast, pick Miracast under "Other ways…" and mirror; then Show File… still
   goes over Cast.
