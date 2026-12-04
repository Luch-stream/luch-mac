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
| AirPlay | `_airplay._tcp` | **the system's own mirroring**, asked for that TV (`SystemAirPlay.swift`) | see below |
| The TV's browser | a `web-` row | the web receiver | nothing to install |
| DLNA | SSDP | never | a live MPEG-TS "video" plays seconds late |

`Mirror Screen` on a row takes the first of Luch, Cast, Miracast, AirPlay that the TV has (`pickMirror`, luchd's
`tv::RANKING`), or the way picked under "Other ways…" when it can show the screen. Media keeps its own order (Luch,
Cast, DLNA); a Miracast sink or an AirPlay screen plays no files from here (the Mac has no AirPlay media sender), so
their rows offer the screen only. `luchctl mirror <tv>` goes the same way.

## AirPlay from a Mac: the system's, not ours

luchd mirrors to AirPlay itself (HAP pairing, `screen.rs`): Linux has nothing else. A Mac has AirPlay screen mirroring
built in (Control Center ▸ Screen Mirroring, Displays settings ▸ +), and it is the better sender in every way that
matters here:

- **Latency**: Apple tunes it end to end with its own receivers (Apple TV, AirPlay 2 TVs); our HAP sender measured a
  75-170 ms lead on Linux. There is nothing for ours to win.
- **Reach**: it mirrors to devices that only take FairPlay (Apple TV 3, Roku, AirPlay receiver apps), which ours cannot
  do at all, and it handles the TV's PIN, "Allow" and the home-only access by itself.
- **The Mac's side**: it draws the desktop at the TV's mode, does HDR, the TV's sound, and Mission Control knows the
  TV as a display. Ours would capture and encode a second copy of what macOS already sends.
- **Cost**: a second AirPlay sender in the app (pairing, keys, timing) to keep up with tvOS changes, for no gain.

So an AirPlay row's **Mirror with AirPlay…** asks macOS to mirror to that TV. The system's own screen output context
(AVFoundation's `AVOutputContext.sharedSystemScreenContext`, what AirPlayUIAgent drives) is given the AirPlay device
whose `deviceid` the row has, found through `AVOutputDeviceDiscoverySession`. That interface is not public: every step
is looked up at run time, and where one is missing, or the device is not listed within 4 s, Displays settings opens
and the menu says which TV to choose there or in Control Center. Stopping is the system's too (Control Center), as is
the picture's latency and quality. `AVRoutePickerView` was considered and left: on macOS it routes a player's sound
and video, not the screen.

Our own AirPlay sender would earn its keep only where the system cannot follow: a group that mixes Luch receivers and
AirPlay screens in step, or AirPlay speakers in step with Luch (luchd's `group.rs`). Neither is in the Mac app yet.

Rows: `_airplay._tcp` with the screen feature bit (7), not a HomePod or an AirPort (`AirPlayDNS`), and not this Mac's
own AirPlay Receiver.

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
Microsoft's adapters; most other TVs do Miracast over Wi-Fi Direct only and are not listed).

1. MS-MICE: TCP 7250 to the sink, SOURCE_READY with our RTSP port and a friendly name (the Mac's computer name);
   the sink connects back from its own address (other addresses are refused). The TV asks once to allow this Mac.
2. WFD RTSP M1-M16, luchd's quirk table (Samsung, LG, Roku, Microsoft): H.264 Constrained Baseline at the sink's best
   mode up to 1080p60, H.265 only where it gives a bigger picture (4K); LPCM 48 kHz stereo when the sink plays it.
   M16 keep-alives every 20 s (none for sinks that refuse them).
3. MPEG-TS per WFD Annex D over RTP/UDP, one clock for picture, sound and PCR, paced in bursts. The sink stalls on a
   still screen, so the last captured picture is encoded again at the agreed rate (`wantsConstantRate`).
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

## What needs a real Mac and TV

- Cast: that a real Chromecast and Google TV take the offer (H.264 High from VideoToolbox, HEVC on Google TV), play at
  100 ms and lower, and that their feedback reads as Open Screen's tests say. The AAC fallback on a TV without Opus.
- AirPlay: that `sharedSystemScreenContext` with the found device starts mirroring on this macOS (the call is not
  public); otherwise the fallback's words are what the person sees.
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
2. **Sound only** to a Chromecast (and a Nest speaker group, which has no screen and is not listed): Sound Only.
3. **AirPlay**: an Apple TV and an AirPlay 2 TV (Samsung, LG). Mirror with AirPlay…: macOS starts mirroring to that TV
   without its own picker (Control Center shows it), or Displays settings opens with the words in the menu; note which
   on this macOS. The TV's PIN or "Allow" is macOS's dialog.
4. **Miracast**: a TV that shows up with the Miracast (MICE) icon. Mirror Screen: "Connecting to …", the TV asks to
   allow this Mac (allow it), the picture within ~5 s; the menu line gives mode and Mbit/s. Leave the screen still
   for a minute: the picture stays live. Stop from the TV's remote: "Stopped on …". With the TV's PIN on: "Pair with
   …" asks for the PIN on the TV; the right one plays, a wrong one says so and Mirror again shows a new one. If nothing connects within 30 s: allow Luch in the macOS firewall.
5. **Ways**: on a TV with Cast and Miracast, pick Miracast under "Other ways…" and mirror; then Show File… still
   goes over Cast.
