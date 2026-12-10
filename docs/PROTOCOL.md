# Luch protocol

Luch pushes a screen, a window, a video or photos from a computer (the *sender*) to a TV or projector (the
*receiver*), the way AirPlay and Cast do: the receiver is always on and announces itself, the sender lists what it
finds and starts a session. v0 is discovery and the control channel in plain TCP; v1 is the same channel over TLS,
with pairing (section 3a) and sealed media (section 4). How it is kept safe, and why so, is in section 8.

## 1. Discovery

A sender finds receivers by itself, whatever the network: a ladder it climbs while nothing is found, each rung
saying what it tries. Everything found any way is checked with the real `hello` (section 3) before it is listed,
and joins the same list. A sender never sends anything through a VPN interface to find a receiver (section 2).

| Rung | Starts | Needs | Typical time to a receiver |
|---|---|---|---|
| 1a mDNS | at once | multicast on the LAN | < 1 s |
| 1b sweep of the subnet | at once, with 1a | unicast between devices | 0.1–2 s on a /24 |
| 1c Bluetooth LE | after 4 s with nothing (or when 1a and 1b both ended) | both in Bluetooth range, then unicast | 1–3 s |
| 1d sound | only when the person asks, after 1c | the TV's speaker and the sender's microphone in one room | 2 s per frame |
| 1e QR code | only when the person asks, with 1d | the sender's camera facing the TV | < 1 s once in view |

Sound and the camera need the person (the TV speaks when asked, the code is held up), and open the microphone and
the camera: a sender climbs to them only when its person asked it to look harder. luchd: `Find("all")`,
`luchctl find`, "Search harder" in GNOME; `Refresh` climbs 1a–1c by itself (docs/dbus.md).

### 1a. mDNS / DNS-SD

| Who | Service type | Port | TXT |
|---|---|---|---|
| Receiver | `_luch._tcp` | its plain control port (default 47800) | `v=0`, `id=<uuid>`, `name=<display name>`, `model=<model>`, `dec=avc,hevc`, `tls=<TLS port>` (default 47802) |
| Sender | `_luchsrc._tcp` | its control port (0 = not listening; still announced so receivers can list it) | `v=0`, `id=<uuid>`, `name=<host name>`, `ask=<TLS port>` when it takes a TV's request for its screen (4n) or its `report_started` (6d); `asks=report` when that port takes only `report_started` (absent: both) |

- `id` is a random UUID made once and kept; names may change, `id` doesn't.
- Both sides browse the other's type, so each can show who is around.
- `v` stays `0`: it is the plain port's version, which every sender speaks (older senders skip any other `v`). `tls`
  says that the receiver also speaks v1 there. Nothing in a TXT record is trusted: a sender that paired with a
  receiver id trusts only that receiver's certificate under it (section 3a), whatever mDNS says.

### 1b. Sweep of the subnet

For networks that drop multicast (hotel and guest Wi-Fi, some mesh systems), a receiver is still a TCP port. The
sender connects to port 47800 of every address of each LAN interface's subnet and says a probe hello where a
connection is accepted:

```
sender   → {"t":"hello","v":0,"id":"<uuid>","name":"<host>","app":"luchd/0.4","want":[],"probe":true}
receiver → {"t":"welcome",...,"probe":true}     the usual welcome
sender   → {"t":"bye"}
```

- A receiver answers a probe like any hello but keeps no session, shows nothing and runs no bench.
- Interfaces: up, running, not loopback and not point-to-point (tun, wg, ppp), nor by name a tunnel or a local
  bridge (`tap`, `tailscale`, `zt`, `docker`, `veth`, `virbr`...). Sockets are bound to the interface (section 2).
- Addresses: the whole subnet, but at most a /22 (1024 addresses) around the sender's own (a hotel's /16 is cut to
  where a DHCP server handing out addresses in order most likely put the TV too); neighbours the kernel already
  knows (its ARP table) first, then nearest to the sender's own address first.
- Bounds: 128 connections in flight, 400 ms to connect, 2 s for the welcome, 20 s in all. A /24 with no host on most
  addresses takes about 1 s.
- A receiver found this way (or by 1c–1e) leaves the list when it stops answering at a later climb; mDNS has its
  own removal.

### 1c. Bluetooth LE

The receiver advertises its **card** (below) as manufacturer data, company id `0xFFFF` (the id the Bluetooth SIG
keeps for tests and for projects without one; the card's `Lu` magic tells it apart). No name, no pairing token:
flags (3 bytes) + manufacturer data (4 + 13) = 20 of the 31 bytes of a legacy advertisement, so it works on every
controller from Bluetooth 4.0. Non-connectable, unless the card carries the PSM of the "direct" channel (4m): then
4 + 15 = 22 bytes, and connectable. Once a second normally, ten times a second for 2 minutes after it heard a sender
looking.

The sender scans (BlueZ: `SetDiscoveryFilter` with `Transport=le`, `DuplicateData=true`; `StartDiscovery` for
12 s) and connects to each card's address and port as in 1b. Receivers heard are listed nearest first (strongest
RSSI). While it scans it advertises a "looking" card (kind 2: magic, kind, its id), non-connectable; a receiver
that hears one may tell its person ("A computer nearby is looking for a TV").

Android: advertising needs `BLUETOOTH_ADVERTISE` (a runtime permission, "Nearby devices", Android 12+) or
`BLUETOOTH`/`BLUETOOTH_ADMIN` (install time, before 12), Bluetooth on, and a controller with LE advertising
(`getBluetoothLeAdvertiser() != null`; many TVs before Android 8 have none). Listening for senders needs
`BLUETOOTH_SCAN` with `neverForLocation`, so only on Android 12+: before it, a scan needs the location permission,
which a TV app should not ask for. Without any of these the receiver goes on without Bluetooth.

### 1d. Sound

On its person's request ("Say the address by sound" on the TV) the receiver plays its card with the pairing token,
three times, 0.4 s apart. A sender listens on its microphone.

- 16-tone FSK, like ggwave: one tone of 16 per 40 ms symbol (4 bits), tone k at `base + 100·k` Hz, `base` = 17000 Hz
  (near-ultrasonic: 17.0–18.5 kHz, hardly heard by adults, carried by TV speakers and laptop microphones) or
  1800 Hz (an audible fallback for speakers that cut the top; senders listen for both). Every tone fades in and out
  over 2 ms, so symbol changes do not click. Peak at half full scale, at the TV's volume.
- A frame: the preamble (tones `0 15 3 12 6 9 1 14`, all different so that a window a symbol off matches nothing),
  then a Reed-Solomon codeword of `[len, payload...]` over GF(256) (polynomial 0x11d, first root α⁰, 8 parity bytes:
  4 wrong bytes are mended), each byte as two symbols, high nibble first. Payload at most 32 bytes.
- Receiving: Goertzel energies of the 16 tones over the middle three quarters of each symbol (Hann window); the
  preamble is searched on an eighth of a symbol and refined to 16 samples; each symbol's timing may move by 1/64 of a
  symbol to follow a sample clock that runs fast or slow; the length is the one whose codeword corrects and agrees.
- Proven in memory only (both sides' tests): 40 dB down with noise as loud as the signal, sample clocks 500 ppm apart
  (a cheap crystal is within 100), a 120 ms clap over three symbols, a steady whistle on a tone, 44.1 kHz output
  resampled to 48 kHz. Test vector: the card `4c75013f0c2a8ec0a80114bab80badf00d` is the tones
  `0f3c691e114c75013f0c2a8ec0a80114bab80badf00d1f8320c0e4ed937c`; `rs("Luch")` = `4c7563681c7c9b839d89732d`.

### 1e. QR code and the pairing token

The receiver's screen shows a QR code (byte mode, error correction H):
`luch://connect?host=<IPv4>&port=<port>&t=<token>`. A phone with Luch opens it; a computer reads it through its
camera, or a person passes it as text (luchd `AddReceiver`). Unknown parameters are ignored; `id=<8 hex>` may be
given and is then checked against the welcome.

The **token** is 8 hex digits, random, kept in the receiver's memory only, shown in the QR code and said by sound,
never put on the air or the network by the receiver. A sender that has it puts it in its hello:

```
sender   → {"t":"hello",...,"token":"0badf00d"}
receiver → {"t":"welcome",...,"token":"ok"|"bad"}          no "token" when the hello had none
```

`ok` proves the sender saw this TV's screen or heard it: it is the right TV, not one at the same address. A probe
does not use the token up; a real hello does, and the receiver shows a new one. On the plain port a valid token
lets the sender in without the Allow on the TV (section 3a): it was in the room. Pairing over TLS still asks for its
code, whose rounds keep a man in the middle out; the token, said aloud and shown to everyone, does not.

### 1f. The card

What a receiver says about itself where there is no room for JSON (1c, 1d), big-endian:

| Bytes | Field |
|---|---|
| 0..2 | `Lu` (0x4c 0x75) |
| 2 | `v << 4 \| kind`: protocol version (0); kind 1 = a receiver, 2 = a sender looking |
| 3..7 | the first 4 bytes of the id (its first 8 hex digits, dashes left out) |
| 7..11 | IPv4 (receiver only) |
| 11..13 | control port (receiver only) |
| 13..15 | L2CAP PSM of the "direct" channel (Bluetooth only, 4m; 0 = none) |
| 13..17 | pairing token (sound only) |

The length tells the last two apart: 15 bytes carry a PSM, 17 a token; a sender that reads only the first 13 bytes
works as before. A card of another version, kind or magic is ignored; a receiver's card without an address too,
unless it has a PSM: a receiver with no usable LAN address sends `0.0.0.0` and port 0 with its PSM. Test vector:
id `0b6f1c2a-…`, IPv4 `0.0.0.0`, port 0, PSM `0x0080` → `4c 75 01 0b 6f 1c 2a 00 00 00 00 00 00 00 80`.

## 2. Networks with a VPN (must work without any setting)

A full-tunnel VPN puts the default route, and often multicast, into the tunnel. Luch never relies on the default
route:

- **mDNS**: browse and publish on physical LAN interfaces only (Avahi does this by itself; tun/wg interfaces are
  not multicast). If you send multicast yourself, set `IP_MULTICAST_IF` per interface.
- **Connections**: every service found comes with the interface it was found on. All sockets to that peer, TCP and
  UDP, are bound to that interface (`SO_BINDTODEVICE`, or bind to that interface's IPv4 address before
  `connect`). Never let the kernel pick the source address by the default route.
- Prefer the peer's IPv4 address on that interface; use IPv6 link-local only with the scope id of that interface.

## 3. Control channel

TCP from sender to the receiver's port: TLS 1.2 or 1.3 to the `tls` port (v1), or plain TCP to the announced port
(v0, older senders). UTF-8, one JSON object per line (`\n`), at most 64 KiB per line.
Every message has `t` (type). Unknown fields are ignored; an unknown `t` is answered with `{"t":"error","code":"unknown","for":"<t>"}`.

```
sender   → {"t":"hello","v":0,"id":"<uuid>","name":"<host>","app":"luchd/0.1","want":["mirror","media","photo"]}
receiver → {"t":"welcome","v":0,"id":"<uuid>","name":"<display>","model":"<model>",
            "decoders":["video/avc","video/hevc","video/av01"],"max":"3840x2160","modes":[]}
either   → {"t":"ping","n":<int>}          answer {"t":"pong","n":<same>}
either   → {"t":"bye"}                     then close
```

- The receiver answers `hello` within 2 s or closes. `modes` lists what it can do now; v0 sends `[]`.
- `decoders`: the video MIME types the receiver decodes in hardware, of `video/avc` (H.264), `video/hevc`,
  `video/av01` (AV1) and `video/x-vnd.on2.vp9` (VP9, not sent by any sender yet). A receiver without the list (an
  old one) takes H.264.
- Either side pings every 10 s while idle; 30 s without any line = dead, close.
- One sender at a time may hold a *session* later; v0 allows any number of connected senders.
- On the TLS port the receiver answers `hello` with `welcome` (`"v":1`) when the sender is paired, else with the
  pairing of section 3a, and the `welcome` after it. On the plain port the `welcome` (`"v":0`, with `"tls_port"`)
  comes at once, but until the person allows that connection on the TV everything but `hello`, `ping`, `pong`,
  `bye` and `error` is answered `{"t":"error","code":"not_allowed","for":"<t>","detail":"..."}` (section 3a).
- `"probe":true` in a hello: discovery asking who is there (section 1b); the receiver answers and keeps nothing.

## 3a. Pairing (v1)

Both sides have a self-signed certificate, made once and kept: the receiver's key stays in the Android keystore, the
sender's in its own config directory, readable only by its user. There is no CA. Each side trusts the other for
being the certificate it *paired* with: it keeps the other's SHA-256 fingerprint (of the certificate's DER), and
that is all it checks. The receiver asks every TLS client for its certificate; the sender checks the receiver's
against its pin, and with no pin yet takes it only to pair.

```
sender   → {"t":"hello","v":1,...,"pair":true}         "pair": the sender has no pin for this receiver: pair even if known
receiver → {"t":"welcome","v":1,...}                    a paired sender: in, nothing on screen
         or {"t":"pair","step":"allow"}                 asking "allow?" on the TV first (something is playing)
         or {"t":"pair","step":"code","digits":6}       the code is on the TV (at once when idle, or after "allow")
         or {"t":"pair_refused","reason":R,"retry_s":N,"detail":"..."} then the connection is closed
sender   → {"t":"pair_commit","round":i,"c":"<hex>"}    one round per digit, i = 0..5
receiver → {"t":"pair_commit","round":i,"c":"<hex>"}
sender   → {"t":"pair_open","round":i,"n":"<hex nonce>"}
receiver → {"t":"pair_open","round":i,"n":"<hex nonce>"}   or pair_refused "wrong_code"
receiver → {"t":"paired"}, then {"t":"welcome",...}
```

`R` is `denied` (Deny on the TV), `dismissed` (Back), `timeout` (nobody answered in 60 s, or no code typed in
2 min), `wrong_code` (with `retry_s` only when this refusal banned the sender), `banned` (`retry_s` until it is asked
about again) or `busy` (another prompt is up or too many came lately; `retry_s`). `retry_s` and `detail` are optional.
A ban comes with a `detail` for the person, saying that someone at the TV can lift it sooner (see Limits below);
a sender shows it as it is, or says the same in its own words.

**The code check.** The TV shows six digits; the person types them on the sender. A commitment is
`SHA-256("luch-pair-1" | role | round | digit | nonce | sender fp | receiver fp)`: `role` is the byte `S` or `R`,
`round` one byte, `digit` its ASCII byte, `nonce` 16 random bytes, the fingerprints 32 bytes each, as this side saw
them in the handshake. In every round both commit before either opens, and the sender opens first; a side that finds
the other's opening wrong stops (the receiver answers `wrong_code`). Both sides then pin. Someone in the middle shows
each side a certificate of its own, so the fingerprints differ on its two sides: it must commit to each digit before
it is opened to it, and gets past the six rounds once in 10^5 tries even if it learns one digit; it never gets a
whole-code hash to try all million codes on offline (section 8).

**On the TV.** A small card in the corner, over whatever plays, which nothing pauses: "Linux Laptop wants to
connect" with the code and Deny, or Allow and Deny while a picture, a video, photos or a document is shown (a
stranger cannot flash a code over a film; Allow then shows the code in the same card). Back closes it, which is not
a refusal. Without the "display over other apps" permission it is a notification with the same buttons.

**Limits.** A sender chooses its own `id` and key, so the receiver trusts neither alone. Refusals (Deny, a wrong
code) count against the key and against the address: after 3 within an hour, both are not asked about for an hour
(`banned`). The ban is kept in memory only. The TV's status screen (its settings on a phone) lists each banned sender,
its name and address, with Unblock: that forgets the refusals of that address and key, and the next request is asked
about as usual. One prompt at a time, and at most 5 in 10 minutes from all senders together (`busy`). At most 20
senders are paired; the least recently used one goes. A sender pairing again under its `id` with a new key replaces
its old key. A paired sender whose hello says `"pair":true` (it has lost its pin) is asked about and shown a code like
a new one, under the same limits; its pairing stays until the right code renews it.

**Home and guest.** At home (the default) pairings stay. In guest mode they last one TV session: they are
forgotten when the TV goes to standby, and 24 hours after pairing in any case, so the next visit asks for the code
again. The status screen switches the mode and forgets all pairings.

**Older senders** (the plain port) cannot pair. Each of their connections is asked about with Allow and Deny (the
card says the sender has no encryption); Allow lets that connection in, nothing is remembered; refusals count
against the address as above; while banned, a connection is answered `not_allowed` with the same `detail` as
`banned` (how long, and that the TV can unblock it) and closed. They get no crash reports and their media is not sealed. A sender that has paired
with a receiver never falls back to the plain port for it: no TLS where there was TLS is refused as another device
under that receiver's name.

## 4. Mirroring (v1)

Modelled on Sunshine and Moonlight: UDP, no jitter buffer, loss answered with a fresh IDR.

```
sender   → {"t":"start","mode":"mirror","video":{"codec":"video/hevc","width":1920,"height":1080,"fps":60,
            "color":{"primaries":"bt709","transfer":"bt709","matrix":"bt709","range":"limited","bits":8}},
            "audio":{"codec":"audio/opus","rate":48000,"channels":2,"frame_ms":5,"sync":false},
            "watch_device":true}                             optional: the heat badge on the TV (section 5)
receiver → {"t":"ready","video_port":P,"audio_port":Q,       or {"t":"error","code":"start_failed","detail":"..."}
            "crypt":"aes-128-gcm","key":"<base64, 16 bytes>"}  over TLS only: the media key of this session
receiver → {"t":"keyframe"}                                 an IDR is needed (start, or after a loss)
either   → {"t":"stop"} / receiver → {"t":"stop","by":"receiver","reason":"back"|"screen_closed"|"screen_not_shown"}
receiver → {"t":"stats","decode_ms":..,"host_ms":..,"fps":..,"lost":..,"dropped":..,"shown_seq":N,"decoder":"..",
            "audio_latency_ms":N,"audio_after_video_ms":N,"video_hold_ms":N,"audio":{...}}
           "audio_latency_ms": the sound's arrival to the ear, p50 (= audio.audio_ms_p50), the same on every
           receiver; "audio_after_video_ms": how far the sound trails the picture; "audio": how it fares, below
           may also carry "battery" (percent), "charging", "thermal"
           ("none|light|moderate|severe|critical|emergency|shutdown"), "power_save", "interactive"
sender   → {"t":"sender_stats","rtt_ms":..,"host_ms":..,"fps":..,"mbps":..,"encoder":"..","res":"WxH",
            "capture":"screen"|"app_hidden"|"screen_off"}            capture optional: see "When sound comes and no picture"
receiver → {"t":"display","current":"WxH@Hz","output":"WxH@Hz","rotation":deg}
           how the picture's screen stands now: once it is up, and again whenever a phone turned it the other way
```

**Colour.** `video.color` says how the picture's pixels are to be read: `primaries` (`bt709`, `bt2020`), `transfer`
(`bt709`, `pq`, `hlg`), `matrix` (`bt709`, `bt2020nc`), `range` (`limited`, `full`), `bits` (8, 10), and for HDR an
optional `hdr_meta`: `max_cll`, `max_fall` (cd/m²) and `mastering` (`r`, `g`, `b`, `white` as [x, y]; `max_nits`,
`min_nits`). A sender sends one of three: SDR `bt709/bt709/bt709/limited/8`, HDR10 `bt2020/pq/bt2020nc/limited/10`,
HLG `bt2020/hlg/bt2020nc/limited/10`, and writes the same into the stream (VUI of H.264 and HEVC, AV1's sequence
header). Every sender picks it by one rule (luch-parity's `spec/hdr.json`): HDR only when its screen is captured in HDR
(in a transfer it can make, its own order first), the codec is HEVC or AV1, `hw.video[codec]["10bit"]` is true, its
encoder makes that codec in 10 bits and `hw.display.hdr` (section 5) shows the transfer (`pq` with `hdr10` or
`hdr10plus`, `hlg` with `hlg`). Otherwise SDR; a sender whose screen is in HDR then sends the system's SDR rendering of
it (tone-mapped), never an HDR picture marked SDR. The Android receiver tells its decoder (`KEY_COLOR_STANDARD`,
`KEY_COLOR_TRANSFER`, `KEY_COLOR_RANGE`, `KEY_HDR_STATIC_INFO`, Android 7+) and tries decoders with a 10-bit profile
first for a 10-bit picture; the screen goes into HDR by itself for an HDR picture. That is why the stream's own VUI must
say the transfer too: on a MediaTek TV (checked on an XGIMI Horizon 20 Pro) the video path switches the screen to HDR10
from the bitstream's VUI alone (PQ in the VUI is enough, without the HDR SEI), while the decoder's keys only mark the
layer (BT2020_ITU_PQ) and leave the screen SDR. Without `color` (an older sender) a receiver reads the stream's VUI alone. The phone sends SDR (MediaProjection's picture is SDR).

**Turning.** On a phone or tablet the picture's screen turns with the device (as the person's auto-rotate allows); a
TV's never does. `display` gives the screen's size the way it stands (`current`, and `output` where the welcome has
it: section 5) once the picture is up and again each time it turns between on its side and upright. A sender that draws a screen of the
receiver's own (a virtual screen at the receiver's mode) makes it again the same way up, with a new `start` on the same
connection, once the turning has settled; a sender that shows its own screen as it is need do nothing, the receiver
fits the picture. Until the first `display` a sender takes the receiver to be on its side: the welcome's `current` is
how the receiver's own screens stood, which may be upright on a phone held on its side.
`output` in `display` is for the record only: a sender sizes the picture from the welcome's (section 5) and does not
size it again when a `display` arrives.

The receiver ends a session itself with `reason` `back` (Back on the remote) or `screen_closed` (Home, another app
on top, or the screen staying off; on Android 8+ the session first goes on without the screen, muted, and ends with
`away_timeout` after 15 minutes if the screen does not come back). A TV whose screen is asleep is woken by `start`; the picture may be stopped for a
moment while the TV wakes up, so a stopped screen gets a second to come back before the session counts as closed,
and the receiver asks for a `keyframe` for the new surface. If the system will not open the screen at all (for 5 s
after Home on older Android, or without the "display over other apps" permission), the receiver asks again each
second and after 8 s ends the session with `screen_not_shown`.

**Audio modes.** No `audio`: picture only, the lowest latency. `audio` without `sync`: the sound plays as soon as
its jitter allows (the playout, below), `audio_after_video_ms` (stats) after the picture. `"sync":true`: the receiver holds each picture back by
that much (`video_hold_ms` in stats), so both come out together, at the cost of that much picture latency. On
Android 7+ the receiver cuts the audio buffer to about 20 ms and `sync` is not worth it; on Android 5 and 6 it
cannot (`limits` in the welcome, section 5), and the sender should let its user choose between the three.

The sender sends from a socket bound to the LAN interface (section 2); the receiver takes media only from the
address of the control connection (the same address family: IPv4 control, IPv4 media). `codec` should be
`bench.prefer` (section 5) when the sender can encode it.

**Sealed media (v1).** With a `key` in `ready`, every frame is sealed with AES-128-GCM as a whole before it is cut
into shards: the shards carry ciphertext, the last one ends with the 16-byte tag, and `frame length` counts the tag.
The nonce is `kind | 0 0 0 | frame sequence (u32) | 0 0 0 0`; the associated data is the 24-byte header with the
shard index zeroed and the parity bit cleared (the same for every shard of a frame). Audio is sealed the same way,
one packet a frame. The receiver opens a frame when its last shard is in, before anything in it counts: one that does
not open is a lost frame (an IDR is asked for), so a forged packet costs a glitch at most. A new key every session;
the sequence never repeats under one key.

**Packet**: a 24-byte big-endian header, then a data shard of up to 1376 bytes.

| Offset | Size | Field |
|---|---|---|
| 0 | u8 | kind: 1 video, 2 audio, 3 clock (section 4k) |
| 1 | u8 | flags: bit0 IDR, bit1 codec config, bit2 parity shard, bit3 new timeline, bit4 clock reply (4k), bit5 redundant sound copies follow (audio) |
| 2 | u16 | shard index |
| 4 | u16 | data shards in the frame |
| 6 | u16 | parity shards (0 for now; Reed-Solomon FEC later) |
| 8 | u32 | frame sequence, per kind, +1 per frame |
| 12 | u32 | pts in µs (capture time, low 32 bits; one clock for video and audio) |
| 16 | u32 | frame length; the frame is the data shards joined and cut to this |
| 20 | u16 | host latency, capture to send, in 0.1 ms |
| 22 | u16 | playout delay D in 0.1 ms (section 4k); 0 = as soon as possible, what older senders send |

**Video**: `codec` in `start` is `video/avc` (H.264), `video/hevc` or `video/av01` (AV1), one the receiver lists in
`decoders`. One access unit per frame, no B-frames, one reference frame, an IDR only when asked for (flags bit0 set
on it and only on it).

- H.264 and HEVC: Annex-B (start codes), parameter sets (VPS/SPS/PPS) inside every IDR access unit.
- AV1: one *temporal unit* per frame, in the low-overhead bitstream format of the AV1 spec (section 5, what IVF and
  WebRTC carry; not the length-prefixed Annex B of the spec, and not the AV1CodecConfigurationRecord `av1C` of
  MP4): OBUs one after another, each with `obu_has_size_field` = 1. Main profile (`seq_profile` 0), 8-bit 4:2:0.
  A temporal delimiter OBU may open the unit (encoders put one there; the receiver drops it). The "IDR" is a key
  frame (`frame_type` KEY_FRAME, shown: it resets every reference; an intra-only frame is not one), and its unit
  carries the sequence header OBU, after the temporal delimiter and before the frame: `TD, SEQUENCE_HEADER, FRAME`
  (a frame header and tile groups instead of the FRAME OBU are fine too). Every unit holds exactly one shown frame,
  as it is to be drawn: no hidden frames for later (alt-ref), no `show_existing_frame`, no frames put off (lag in
  frames 0), so no extra delay; tiles, metadata OBUs and padding are fine. An encoder that hands the sequence header out separately (a
  codec-config buffer, often an `av1C` record: `0x81`, three bytes, then the OBUs) still sends it in every key
  frame's unit. The receiver keeps the last sequence header it saw and gives it to a decoder it makes again (a new
  surface) in front of a key frame that came without one, but senders must not count on that.
**Audio**: `codec` in `start`'s `audio` block is `audio/opus` (also when `codec` is left out) or `audio/pcm`, one the
receiver lists in `hw.audio` (section 5). Every sound packet
carries one whole frame in one datagram, under the same 24-byte header (kind 2, shard index 0, one data shard), the
same `pts` (the frame's first sample, on the video's clock), the same playout delay D and the same sealing as any frame.

- `audio/opus`: one Opus packet per datagram. A codec-config packet (flags bit1) carries the 19-byte OpusHead; it
  comes first and again with every video IDR. The receiver takes its pre-skip as the decoder's delay once, for the
  stream: a repeated OpusHead is not applied again (that would cut the pre-skip out of the sound each time). Sealed,
  an OpusHead needs a sequence number of its own (the nonce); it takes it from the top half (bit 31 set, counting up),
  so that the frames' own numbers run on without a gap: a gap is a lost frame to the receiver.
- `audio/pcm`: raw PCM, signed 16-bit little-endian, interleaved (left, right), 48000 Hz, 2 channels (`rate` 48000,
  `channels` 2), frames of at most 5 ms: 240 samples per channel, 960 bytes, `frame_ms` 5. No codec-config packet and
  no OpusHead: the first packet is sound. The frame is played as it is; a length that is no whole number of samples
  is cut to whole ones.

Why both. PCM has no codec delay (Opus adds its 2.5 ms look-ahead and the decoder's own buffering), needs no decoder
(an Apple receiver has no Opus in the system; a MediaCodec decoder is one more thing that fails), and is what ALVR
sends from a PC to a headset. It costs about 1.5 Mbit/s (48000 × 2 × 16 bits, plus a header every 5 ms) against
Opus's 128 kbit/s, which is nothing on a wired LAN or next to the picture, but is twelve times the airtime on a busy
Wi-Fi. A receiver lists the formats it plays best first, and a sender sends the first of them it can (section 5).

A receiver refuses a start whose sound it does not play with `{"t":"error","code":"codec","detail":"<the codec>",
"for":"start"}`; the sender may start again without `audio`, and the picture then goes on silent.

**Redundancy.** To a receiver whose welcome has `hw.audio_red` (section 5), a sender may put copies of earlier
frames into each sound packet, so that a frame lost on the way is still played from a later packet. Flags bit5 set;
after the frame's `frame length` bytes come a u8 count, then each copy: the earlier packet's 24-byte header as it was
sent, then its payload as it was sent (sealed, with its tag: the same bytes under the same nonce, nothing new), that
header's `frame length` long. Which frames: Luch's senders copy n−2 and n−4 with 5 ms frames (two lost in a row are
repaired too), n−1 and n−2 with 10 ms frames, n−1 with longer ones, so each repair comes 10 to 20 ms after the frame.
The datagram stays within the header and one shard (1400 bytes): a copy that does not fit is left out, so raw PCM's
960-byte frames never carry one. A receiver opens each copy with its own header as associated data, plays a copy of a
frame it has not had, and ignores the rest; while losses come, its playout delay also covers the copies' wait. An older
receiver reads `frame length` bytes and never looks past them.

**Playout.** Every sound frame is played at its `pts + D`. With a group (4k) D is the group's, on the group's clock.
Otherwise (D = 0 in the header, what senders without a group send) the receiver chooses D itself: it reads the
sender's clock from the arrivals (the floor of arrival − pts over the last half minute, whose slope is the two
clocks' drift), and takes for D the 95th percentile of how late packets came above that floor over the last 10 s,
or the lateness of a packet later than that, held 60 s and then falling 1 ms a second (at most 100 ms), plus its output's own path (at its recent peak), its decoder's lag and a 3 ms margin. D rises at
once when more is needed, by whole pitch periods of the sound just played where it has them (no fade, no step in
the wave; the regulator takes the remainder), else behind a fade; it falls by gliding 0.5 ms a second once it has
been 4 ms over the need for 10 s, in one step only if more than 100 ms over. The
playout keeps the track filled to its buffer and nothing beyond, so nothing is ever dropped for want of room; the
sender's and the DAC's clocks are followed by dropping or repeating single frames (at most 0.1 %, each folded into its
neighbours), and anything more than 20 ms off is set right at once behind a 3 ms fade. The receiver measures the first
half second before it plays.

The Mac and iOS receivers (LuchPlayout) and luch-recv hold no lateness for a minute, of a late packet or of a stall:
on a Mac's Wi-Fi, which stops for 40 to 80 ms every second or so and for 150 to 250 ms every 10 to 20 s, that kept
250 to 300 ms of delay. Their D (without a group) is the larger of the 95th percentile of the last 2 s's lateness and
the 95th percentile of the latest arrival of each half second over the last 30 s (as WebRTC's NetEq keeps it), never
more than 30 ms, plus the output's cycle and a margin; it rises at once and falls by 1 % of the time passed. A frame
not there in time with nothing after it (a stall) is waited for, the sound stretched a pitch period at a time, and
played when it comes; what that added is caught up by leaving out one period at a time, cross-faded, at most every
100 ms (30 ms beyond 50 ms late). With frames after it there, it is concealed for its length and skipped. Every gain
change takes 5 ms or more; concealment fades out by 90 ms, when the sound stops and starts again at D.

**Loss.** A sound frame that never comes (a gap in the sequence, no copy in time) is stood in for when its time comes,
never left as a click: the end of the frame before it played backwards under a short fade (3 ms, raised cosine) to
silence, for the lost frame's length, and the frame after it faded in. A frame that comes late or out of order is
played in its place if its time has not come (Opus is decoded in sequence: the decoder waits for a missing packet until
its time, then goes on without it). The same for both formats (Opus after its decoder).

**Sound stats.** `stats` carries `"audio"` in every session with sound, the same names on every receiver, counted
from the session's start:

| Field | |
|---|---|
| `underruns` | the output ran dry (Android: `AudioTrack.getUnderrunCount`) |
| `overflow_dropped` | frames dropped because the output was full (0 where the playout never overfills) |
| `plc` | frames stood in for (lost, or not in time) |
| `late` | frames that came after their time had gone by |
| `dropped`, `repeated` | single frames dropped or repeated to follow the clocks |
| `resyncs` | jumps of more than 20 ms set right behind a fade (and each change of D taken at once) |
| `rate_ppm` | the drop (+) or repeat (−) rate in use now |
| `target_ms` | D now |
| `audio_ms_p50`, `audio_ms_p99` | arrival to the ear, ms, over the last frames |

A receiver may add its own fields; Android adds `stretches` (rises of D taken as whole pitch periods of the sound just
played, not counted in `resyncs`), `repaired` (frames played from a redundant copy), `decoder_full`
(packets the Opus decoder had no room for), `decode_ms` (the Opus decoder's lag, p99, which D also covers), `output_ms` (the output's own path that D covers: `audio_ms_p50` less it is the receiver's own share), `track_rate` (the rate the track runs at: the output's own, 44100 on some
TVs, the sound resampled to it), `fast` (the track got the system's low-latency path, Android 8+), and without a group
`jitter_ms` (the lateness D covers), `sender_ppm` (the sender's clock against this one) and `target_rises`. The Mac
and iOS receivers and luch-recv add `repaired`, `jitter_ms`, `stretched` (of `plc`, pitch periods stretched while a
frame was waited for) and `accelerated` (periods left out to catch up).
`out.audio_concealed` (section 4k) is `plc` again, for older senders.

**Receiver rules**: a frame goes to the decoder the moment its last shard arrives. A frame is lost when a packet of a
later frame arrives; after a loss everything is dropped until an IDR, which is asked for once a frame completes
again, and again after about RTT + 100 ms if none comes. Of the frames decoded at once only the newest is drawn.

**Who may take the screen.** A `start`, `photo`, `media` or `doc` while something is shown goes on at once when it
comes from the computer whose show it is: the same `id` in its hello, on any of its connections (a Mac casts on
one and mirrors on another). That computer wants something else shown, so the old show ends: a session or show on
another of its connections gets `{"t":"stop","by":"receiver","reason":"replaced"}`. The same connection's same kind
(another quality of a video, the screen switched within a session) replaces itself as before. From another computer
the TV asks its person (the card of section 3a, with its own question); Allow ends what is shown, with that stop to
its sender, and lets the new one in; Deny, Back or no answer is `{"t":"error","code":"busy","for":"<t>"}`. The TV asks
one thing at a time: while a pairing (3a) or another question is up the request is `busy` at once, with nothing shown,
and a question goes away when its sender disconnects.

**When sound comes and no picture.** A receiver that got sound (or `sender_stats`) and not one video datagram, of any
kind, in the first 5 s of a session (each `start` counts as one) says so on its screen in plain words, in its log and
in a problem report, and says it again only when the reason changes; the words go when the first video datagram comes,
and its log then says how late. The reason comes from the sender's latest `sender_stats`, the last `fps` it gave (luch-parity's
`spec/no_picture.json` is the rule): `capture` `app_hidden` (the person shared one app and it is not on the sender's
screen: open it there), `screen_off` (the sender's screen is off), else `fps` 0 (the sender makes no picture: stop and
start again there), `fps` above 0 (it sends and none arrives: the network drops it), no `fps` at all (an older
sender: no picture yet). `capture` (optional, protocol/schema/sender_stats.json) is what the sender's capture shows
now: `screen` (the default), `app_hidden` (Android 14+: MediaProjection's `onCapturedContentVisibilityChanged`; the
Mac: the one window shared is off the screen, minimized or its app hidden, and gave no frame for a second) or
`screen_off` (the Mac: the captured display asleep or the screen locked); a value a receiver does not know reads as
absent. A sender whose shared app goes off its screen tells its person at once that the TV now gets the sound alone
(the Mac: a notification). A sender's encoder that makes no first frame in 3 s with its screen on and drawn (the shared
app shown) is nudged (Android: the display given its surface again, which draws a frame; the Mac: a key frame asked
for and the last captured frame given again) as a still one is, and broken when 3 nudges 2 s apart bring nothing: the
ladder's next rung takes over ("A later start in the same session"). Android's log lines (the Mac's receiver writes the
same after `viewer: `, its end line as `mirror ended: in=.. decoder=.. datagrams=.. sound=..`):

```
no picture 5 s after the start: <reason>; sound packets N, video datagrams 0, sender says fps F[, capture C]
                                                                    (or ", no sender_stats")
video from <addr>:<port>, <ms> ms after the start[: the picture came late, after the TV said it had none]
mirror ended: in=.. rendered=.. dropped=.. lost=.. decoder=.. datagrams=<video datagrams> sound=<sound packets>
```

## 4a. Photos

A sender shows pictures full screen, one at a time, in a list the person can go through on the remote. The receiver lists
`"photo"` in `modes` (welcome) when it can; the sender says `"photo"` in `want`.

```
sender   → {"t":"photo","index":0,"items":[{"url":"http://<sender>:<port>/<token>/0","mime":"image/jpeg","name":"IMG_1.jpg"}, ...]}
receiver → {"t":"photo_ready"}            or {"t":"error","code":"photo_failed"|"busy","detail":"..."}
either   → {"t":"photo_index","index":n}  the receiver after every turn, the sender to turn to another photo
either   → {"t":"photo_view","index":n,"zoom":z,"cx":x,"cy":y}   how far into photo n the TV looks
either   → {"t":"stop"}                   receiver adds "by":"receiver","reason":"back" when the person leaves
```

- The files do not go over the control channel (a line is at most 64 KiB). Each `url` is a plain HTTP GET the sender serves
  for the time of the session, with a random token in the path and only to the receiver's address. At most 200 items.
- The receiver must refuse a list whose links point anywhere but the address the control connection came from, and fetch
  with a plain `HTTP/1.0 GET` (Android refuses cleartext through its own HTTP stack; the link is on the local network).
- `photo_index` is like a document's `doc_page` (4g): a phone's notification goes to the next photo with it, and
  shows which one is up from the receiver's. An older receiver answers it `unknown`; a sender then sends the whole
  `photo` again with the new `index` (and takes the `stop` with `reason` `replaced` that the receiver sends to the
  same connection for the old list as part of it).
- `photo_view` zooms: `zoom` 1 is the whole photo fitted on the screen (at most 8), `cx`, `cy` the centre of what is
  seen as fractions (0 to 1) of the upright photo's width and height, so both ends mean the same part whatever their
  screens. The receiver says it after each change made with its remote (OK goes to 2×, 4×, then back to 1; the
  arrows move a third of the screen while zoomed, and turn photos only at 1; Back first goes back to 1); the sender
  sends it as the person pinches and drags, as often as the connection takes, the last one always. Neither says the
  other's back. Each keeps the view inside the photo and ignores one whose `index` is not the photo up; a turn
  starts the next photo at 1. The receiver draws the part seen from the original file at the screen's sharpness
  (Android: BitmapRegionDecoder), not from a picture decoded whole. An older receiver answers `unknown`, and the
  sender stops sending it.
- `image_types` (welcome, optional): the picture formats this receiver decodes, as MIME types, for example
  `["image/jpeg","image/png","image/webp","image/gif","image/bmp","image/heif","image/avif"]`. JPEG, PNG, WebP, GIF
  and BMP are always there; `image/heif` (HEIC included) and `image/avif` only when the receiver's own decoder read a
  sample of each (Android: HEIF from 9, AVIF from 12 on some devices, later on others). A sender sends a photo whose
  type is listed as the original file, and a JPEG made from it (upright, `"mime":"image/jpeg"`) when it is not; a
  receiver without the field gets originals, as before. `image/heic` counts as `image/heif`.
- A new `photo` replaces the list. The receiver shows each picture fitted on black, rotated by its EXIF orientation,
  down-scaled to what the screen can use; left and right on the remote (or a swipe) go to the neighbour, Back leaves.
- Something already on the screen (a mirroring session, photos, a video, a document): see "Who may take the screen"
  in section 4.

## 4b. Media

A sender hands the receiver a video (or a sound) to play itself, in the file's own quality, the way Cast and AirPlay
do: the picture does not depend on the sender's screen. The receiver lists `"media"` in `modes` when it can.

```
sender   → {"t":"media","via":"direct"|"sender",
            "src":[{"url":"...","mime":"video/mp4"|"application/vnd.apple.mpegurl"|...,"w":3840,"h":2160,"codec":"hevc"}],
            "headers":{"Referer":"...","User-Agent":"...","Cookie":"..."},
            "title":"...","poster":"<url>","start":12.5,"rate":1.0,"paused":false,
            "subs":[{"id":"s1","url":"...","mime":"text/vtt"|"application/x-subrip","lang":"en","label":"English"}]}
receiver → {"t":"media_ready"}            or {"t":"error","code":"media_failed"|"busy"|"bad_link","for":"media","detail":"..."}
receiver → {"t":"media_state","state":"loading"|"playing"|"paused"|"ended"|"error","pos":12.5,"dur":3600.0,
            "rate":1.0,"live":false,"w":3840,"h":2160,"by":"receiver"|"sender",
            "tracks":{"audio":[{"id":"a0","lang":"en","label":"..."}],"sub":[{"id":"s1","lang":"en","label":"English"}]},
            "sel":{"audio":"a0","sub":null},"detail":"<on error>"}
sender   → {"t":"media_cmd","do":"play"|"pause"|"toggle"|"seek"|"skip"|"rate"|"audio"|"sub"|"state",
            "pos":<s, seek>,"by":<s, skip, may be negative>,"rate":<rate>,"id":<track id, audio/sub; null = subtitles off>}
either   → {"t":"stop"}                   receiver adds "by":"receiver","reason":"back"|"ended" when it ends by itself
```

- **What is played.** `welcome` lists the MIME types `media` plays in `media_types`; a receiver that plays DASH lists
  `application/dash+xml` there (and Smooth Streaming `application/vnd.ms-sstr+xml`). A sender casts a DASH manifest
  only to a receiver that lists it; older receivers (MediaPlayer) do not. `src` lists the same content in one or
  more forms (the `<source>`s of a page, or the variants a
  site offers); the receiver plays the best one it can: a MIME type it can play, a codec it can decode (`decoders`),
  no bigger than its `max`, then the biggest. An HLS or DASH playlist is one `src`: the receiver picks its variant
  itself, up to its own screen, which is what makes a 4K video play in 4K from a sender with a 1080p screen.
- **Who fetches.** `via:"direct"`: the receiver fetches from the internet itself (the sender may be switched off
  meanwhile). It must refuse links to loopback, link-local and private addresses other than the sender's own (a
  sender must not make the TV reach into its network), with `bad_link`. `headers` (only `Referer`, `User-Agent`,
  `Origin`, `Cookie`, `Authorization`; others are ignored) go with every request. `via:"sender"`: every link points at
  the sender's address, as for photos (section 4a): local files, or a stream the sender relays (a page behind a VPN, a
  site that needs the browser's cookies, Wi-Fi Direct). A relayed HLS playlist or DASH manifest comes with its links
  pointing at the sender too (a manifest gets a `BaseURL` of a folder the sender relays, as its pieces' names are
  templates). The sender serves HTTP/1.1 with `Range`, so the receiver can seek.
- **State.** The receiver owns the playback; a sender (and the page, the remote, a phone) only asks. `media_state`
  goes to the sender that started it on every change of `state`, `rate`, tracks or a seek, and every 5 s while
  playing; between them the sender moves `pos` on by `rate` × elapsed time. `"do":"state"` asks for one now. `by` says who caused the change (the
  remote or a `media_cmd`), so a sender can show "paused on the TV". `dur` is `null` for a live stream (`live:true`).
  While it waits for data in the middle of playing, the state is `loading` again, so a sender's clock stops too. A
  live stream ignores `start` and `seek` (the position a page's player had in its own window of it), and its `pos`
  is how far it has played since it started on this receiver.
- **On the TV.** OK or Play/Pause toggles, left/right skip 10 s (held: the target moves on, 30 s steps after a while,
  and the seek happens when the key is let go), up shows the controls, down opens the list of speeds, the menu key or a
  long OK opens speed, sound track and subtitles, Back stops. The controls hide after 3 s.
- A new `media` replaces the one playing; with anything else on the screen, see "Who may take the screen" in
  section 4. Subtitles from
  `subs` are fetched under the same rules as the media; WebVTT, SubRip and ASS/SSA (text only) are understood.

## 4c. Sleep

```
sender   → {"t":"sleep"}
receiver → {"t":"sleeping"}               then the TV goes to standby, as with the remote's power key
           or {"t":"error","code":"sleep_unavailable","for":"sleep","sleep":"off"|"no"}
```

`welcome` carries `"sleep"`: `"on"` (works), `"off"` (the person has not turned it on: Android lets an app put the
screen to sleep only through an accessibility service, which the receiver asks for once) or `"no"` (before Android 9).
Waking a TV that is off, through a receiver that is on: section 4l.

## 4d. Sound only, now playing and media keys

A sender plays its sound on the receiver like a speaker: `start` with `"mode":"audio"` and an `audio` block, no
`video` (section 4), in either sound format (`audio/opus` or `audio/pcm`, section 4). The receiver lists `"audio"` in `modes` when it can, answers `ready` as usual (`video_port` may
be ignored) and shows what plays instead of a picture, or nothing at all on a device without a screen.

```
sender   → {"t":"now_playing","title":"...","artist":"...","album":"...","app":"Spotify","art":"<sender link>",
            "state":"playing"|"paused"|"stopped","pos":12.5,"dur":215.0,"can":["play_pause","next","previous","seek"]}
receiver → {"t":"media_key","key":"play_pause"|"play"|"pause"|"next"|"previous"|"seek_forward"|"seek_back"|"stop"}
```

- `now_playing` may come at any time while a session runs (sound only or mirroring), whenever the sender's player
  changes; every field may be left out. `art` follows the photo rules (section 4a: a link on the sender).
- `media_key`: what the remote asks for when the sender's player is the one to obey: the media keys during any
  session, and in sound only also OK (play_pause) and left/right (previous/next). A sender passes it to its own
  player (MPRIS on Linux) and sends a fresh `now_playing`. The receiver never sends it while it plays `media` itself:
  then its own player obeys.

## 4e. Volume

```
sender   → {"t":"volume","level":0..100}  or {"t":"volume","step":1|-1}  or {"t":"volume","muted":true|false}
receiver → {"t":"volume","level":N,"muted":B}         its music volume now: after a change from either side
```

`welcome` carries the same `"volume":{"level":N,"muted":B}` when the receiver lets apps set its volume, and leaves it
out when it does not (some TVs keep the volume in the amplifier, out of Android's reach). Older receivers sent
`"volume":null` then: read it as left out.

**The TV's levels next to its name.** A sender shows each TV's volume, and its battery when it has one and it is not
full, in its menu or list as soon as it opens, not only after its person changed something:

```
receiver → {"t":"device","battery":N,"charging":B}    the battery now: after its percent or the cable changed
```

- *Where they come from.* `welcome.volume` and `welcome.hw.device` (`battery`, absent without a battery;
  `charging`, section 5). The receiver sends `volume` (above) and `device` to every connected sender whenever they
  change, in a session or not: `device` on every percent the battery moves and at once when the cable goes in or
  out, never for the battery broadcast's other news; no `battery` in it without a battery. In a session `stats`
  repeats them too (section 5): the last one heard of any of these wins.
- *The short query.* When its menu, tray or popup opens, a sender asks the Luch TVs it lists with the probe hello
  of section 1b (`"probe":true`; the TV shows nothing, keeps nothing and runs no bench) on the plain port, or on the
  TLS port with its pin for a paired TV, and reads the welcome. Every hello of the query is a probe hello. The
  connections go out together; each is given 1.5 s in all, connecting and the welcome together, then `bye`. The
  menu never waits for them: it opens with what the sender knew (its last query, its discovery's welcome, a
  session's messages) and fills in each answer as it comes; a sender whose list is asked for by a program (a
  browser's popup, `luchctl list`) answers at once with what it knows and sends the answers after it as they come.
- *Whom it asks* (luch-parity's `spec/levels.json`, `ask`, holds every sender to it). A TV is asked only when all of:
  - this sender is not connected to it and not sending to it: a session's own messages keep it current;
  - it speaks the probe: its last welcome carried `tls_port`, or its mDNS TXT `tls` (section 1a). One without
    (older than 0.5) takes a probe hello for a real one, says "connected" and runs its bench: it is not asked, and
    shows what discovery or a session told;
  - it was not asked in the last 5 s, answered or not, so that a menu opened again and again, a mouse moving over a
    tray icon or a program listing in a loop do not knock on a TV more than once in 5 s.
- *What a later line changes.* The sender keeps each value it read until a good one replaces it: the volume's
  `level`, `muted`, the `battery` and `charging`, each on its own. A field missing or of the wrong type (`level`
  and `battery` numbers, `muted` and `charging` booleans) changes nothing, in a welcome as in a pushed line: a
  welcome without `volume`, a `volume` with only `muted` (which changes the mute alone), a `device` whose `battery`
  is not a number all keep what was there. Before anything was heard `muted` and `charging` are false; the volume
  is shown only once a `level` was heard, the battery only once a `battery` was.
- *A TV that does not answer.* A query that fails (no connection, or no welcome in its 1.5 s) leaves the values as
  they are while they are less than 2 minutes old (from the last line that changed or confirmed any of them); a
  failed query with older values clears them, and the TV shows nothing next to its name until it answers again.
  It is not asked again before its 5 s are up.
- *Other TVs.* A Google Cast TV: `volume.level` (0..1) and `volume.muted` of its `RECEIVER_STATUS`, from a
  `GET_STATUS` when the menu opens and from every status it sends in a cast. A DLNA renderer with
  RenderingControl: `GetVolume` (`CurrentVolume`, 0..100) and `GetMute` (`CurrentMute`, `1`/`true` is muted) of
  channel `Master`. Neither has a battery. A TV or way that tells nothing shows nothing.
- *How it reads,* the same text on every sender (luch-parity's `spec/levels.json` holds them to it). The volume: the
  level rounded to a whole percent (halves up) and held to 0..100, after 🔊, or after 🔇 when muted: `🔊 35%`,
  `🔇 35%`. The battery, only when `battery` is present and below 100% (rounded and held to 0..100 as the
  volume is; a full one, charging or not, shows nothing): 🔌 when `charging`, else 🪫 at 20% or less, else 🔋:
  `🔋 80%`, `🔌 80%`, `🪫 15%`. Both: volume first, ` · ` between: `🔊 35% · 🔋 80%`. Where the system has no 🪫
  (U+1FAAB, Emoji 14: Android before 13, Windows 10) the low battery reads `🔋 15% !` instead. The battery is
  shown below 100% whatever "Watch the TV's heat" says: that switch is for the heat badge and the warnings
  (section 5).

## 4f. The TV's own apps

Some links play better in the TV's own app than as a stream: the app has the person's account, and the site hides
its stream from a browser. The receiver lists the apps it knows and has in `welcome` as `"apps":["youtube"]`.

```
sender   → {"t":"open_app","app":"youtube","id":"<video id>","start":<s>}
receiver → {"t":"app_opened","app":"youtube"}   or {"t":"error","code":"no_app","for":"open_app"}
```

`youtube`: `id` is the video id (`v=` of a watch link, the path of a youtu.be link). The app then plays on its own,
outside Luch: there is no `media_state` for it.

## 4g. Documents

```
sender   → {"t":"doc","url":"<sender link>","mime":"application/pdf","name":"...","page":0}
receiver → {"t":"doc_ready","pages":N}    or {"t":"error","code":"doc_failed"|"busy","for":"doc","detail":"..."}
either   → {"t":"doc_page","page":n}      the receiver after every turn of a page, the sender to turn one
either   → {"t":"stop"}
```

PDF only: a sender turns other documents (text, office files, code) into PDF first. The link follows the photo
rules (section 4a). The receiver draws each page sharp at its own resolution. On the TV, left/right turn the page,
OK switches between the whole page and the page's width (then up/down scroll), Back stops. A presentation clicker
plugged into the TV works too: Page Up/Down turn the page, B or `.` blank the screen (below), F5 and Escape (its
start button) bring the picture back and never close the document.

## 4h. Pointer, ink and a blank screen

A presenter points at and draws on what is shown: a document page, a photo, a video, a mirrored screen. The
receiver draws the pointer and the ink itself, over the picture, at its own resolution: they stay sharp on a 4K TV,
add no encoding delay and never end up in the video. The receiver lists `"ink"` in `modes` when it can.

```
sender   → {"t":"pointer","x":0.42,"y":0.31}           the laser pointer at that point; shown if it was hidden
sender   → {"t":"pointer","show":false}                hides it
sender   → {"t":"ink","do":"stroke","id":7,"color":"#e53935","width":0.004,"points":[x0,y0,x1,y1,...]}
sender   → {"t":"ink","do":"stroke","id":7,"points":[...]}   more points of stroke 7, while it is being drawn
sender   → {"t":"ink","do":"undo"}                     takes the newest stroke away
sender   → {"t":"ink","do":"clear"}                    takes all strokes of what is shown away
either   → {"t":"blank","on":true|false}               the screen black (or back), as the B key of a clicker
```

- **Where.** `x` and `y` are fractions of the picture shown, from its top left corner: the PDF page, the photo, the
  video frame, the mirrored screen; not of the TV's screen. The receiver maps them to wherever the picture is drawn
  now (bars, a zoomed or scrolled page, a cropped mirror), so a sender never needs to know the TV's layout. Values
  outside 0..1 are clamped. `width` is a fraction of the picture's width (0.004 is about 8 px on a 1080p screen).
- **Ink.** `color` is `#rrggbb` or `#rrggbbaa` (a highlighter is translucent). A stroke whose `id` the receiver has
  already got gets the new points appended; `color` and `width` are only read the first time. A stroke is drawn as it
  arrives, so a sender sends the points of a stroke being drawn every 30 ms or so, not at its end. At most 2000
  points per message and 20000 per stroke, 500 strokes per page; the oldest stroke goes first.
- **Per page.** Strokes belong to the page or photo they were drawn on: turning away and back shows them again.
  They are kept until the document, photos or session end. A video or a mirrored screen has one layer.
- **Pointer moves** are coalesced by the sender: at most one every 16 ms (the TV's frame), always the newest
  position and always the last one. The receiver only keeps the newest position and draws it at the next frame;
  nothing is queued, so a slow network never makes the pointer trail behind.
- **Blank.** The receiver covers the screen with black; the pointer and the ink are hidden too. It sends `blank`
  back after every change, whoever made it (a clicker on the TV, or the sender). Turning the page ends it.
- Only the sender of what is shown may point and draw; messages from others, or while nothing is shown, are ignored.
  None of these messages is answered (they are frequent), except by an older receiver with `unknown`: a sender
  checks `modes` for `"ink"` first.

## 4i. Input: the receiver drives the sender

During a mirroring session the receiver's touch screen, stylus, keyboard, mouse and gamepads can control the
sender: a tablet showing a laptop's desktop, a TV with a keyboard or a gamepad plugged in. The sender's person
decides first.

```
receiver → welcome … "input":["touch","stylus","keyboard","mouse","gamepad"],"touch_points":10,"input_sealed":true
sender   → hello  … "want":[…,"input"]
receiver → {"t":"input_request","devices":["touch"]}
sender   → {"t":"input","grant":"once"|"always","token":"<16 hex digits>","accept":["touch","pointer","keyboard","gamepad","pen"],
            "area":[2560,1440],"sealed":true}
           or {"t":"input","grant":"no"}
sender   → {"t":"input","grant":"off"}            control taken back during the session
```

- **Capabilities.** `input` in the welcome lists what the receiver can capture at all (`touch` for a touch screen,
  `stylus` when a stylus has been seen or the screen takes one, `keyboard`, `mouse`, `gamepad` for what is plugged in
  now or can be). A sender that can inject input says `"input"` in its hello's `want`; without it the receiver never
  asks and keeps its touch screen for its own controls.
- **Asking.** The receiver sends `input_request` the first time the person uses a device of a kind in a session
  (the first touch on the picture, the first key of a keyboard), and again for a kind not asked for before. Input is
  not sent before a grant; what is done meanwhile is dropped. The sender asks its person ("May Living room TV
  control this computer?": allow once / always / no). `always` is remembered per receiver `id`: the next session's
  grant comes right after `ready`, without a request. `no` holds for the session: the receiver asks no more.
- **The grant.** `token` goes into every input datagram; `accept` is what the sender can inject now (a sender
  that has no touch screen device turns touches into the pointer itself; `pen` with pressure needs uinput on Linux,
  see luch-linux `docs/input.md`). `area` is the size of the shown area in the sender's logical pixels, for relative
  motion. `sealed`: the sender takes sealed input (version 1, below). A grant ends with the session.
- **The remote stays the receiver's.** Keys of the TV remote (D-pad, OK, Back, Home, media keys) keep their meaning
  on the receiver; only full keyboards, mice, gamepads, the touch screen and the stylus go to the sender. Back from
  the system (a phone's gesture or button) still ends the session.

**Datagrams.** Input goes as UDP from the receiver's video socket to the address and port the video comes from: the
sender's firewall lets it in as the answer of a flow it opened, no port is added to `ready`, and the VPN rules of
section 2 hold by themselves. The receiver marks it DSCP EF (the Wi-Fi voice queue). The first byte is the kind,
as in section 4, but the header is the input one:

| Offset | Size | Field |
|---|---|---|
| 0 | u8 | kind: 3 input |
| 1 | u8 | version: 0 in the clear, 1 sealed (below) |
| 2 | u16 | reserved, 0 |
| 4 | u32 | packet sequence, +1 per packet; older or repeated ones are dropped (compared with wrap-around) |
| 8 | u32 | time of the newest change in it, µs on the receiver's clock (low 32 bits) |
| 12 | u64 | token from the grant (16 hex digits = 8 bytes, big-endian) |
| 20 | … | records: u8 type, u8 length of what follows, then that many bytes; unknown types are skipped. Version 1: the records sealed, then the 16-byte GCM tag |

All numbers are big-endian. Positions are normalized to the picture: `x`, `y` are 0…65535 from the left/top edge
to the right/bottom edge of the video frame as sent (the receiver's own bars and crop are taken out). The records
carry **state, not events**, so a lost datagram loses nothing but one in-between position:

| Type | Record | Payload |
|---|---|---|
| 1 | touch | u8 n, then n × {u8 id, u8 tool, u16 x, u16 y, u16 pressure}: every contact that is down now. `id` stays the same while a contact is down (0…15). `tool`: 1 finger, 2 stylus, 3 eraser; +0x40 the stylus's button is held, +0x80 hovering (near the screen, not touching). `pressure` 0…65535, 0 when unknown. n = 0: everything is up. |
| 2 | pointer | u8 buttons (bit 0 left, 1 right, 2 middle, 3 back, 4 forward), u8 flags (bit 0 `x`/`y` valid, bit 1 the wheel is smooth: a touchpad), u16 x, u16 y, i32 rel x, i32 rel y (running totals of relative motion since the session began, 1/16 of a logical pixel of `area`), i32 wheel y, i32 wheel x (running totals, 120 per wheel notch, positive = down / right) |
| 3 | keys | u16 number of the first event, u8 n, n × {u16 code, u8 1 down / 0 up}, then u8 h, h × u16 code held now. Codes are Linux evdev `KEY_*`/`BTN_*` numbers. |
| 4 | gamepad | u8 index (0…3), u8 flags (bit 0 connected; 0 = unplugged), u32 buttons, i16 left x, left y, right x, right y (−32768…32767, y positive down), u16 left trigger, right trigger (0…65535) |
| 5 | pen | u8 n, then n × {u8 id, u8 valid, i16 tilt x, i16 tilt y, u16 rotation, u16 distance, u8 buttons}: `id` is the type-1 contact it adds to. `valid` bits: 0 tilt, 1 rotation, 2 distance, 3 buttons. `tilt x`/`tilt y`: the pen's tilt from the screen's normal towards +x (right) / +y (down), hundredths of a degree, −9000…9000 (the convention of Linux `ABS_TILT_X/Y`, Windows `tiltX/tiltY`, W3C PointerEvent `tiltX/tiltY`). `rotation`: the barrel's rotation about its own axis, hundredths of a degree 0…35999 (Apple Pencil Pro roll, Wacom Art Pen). `distance`: height above the screen while hovering, 0 touching … 65535 at the edge of detection. `buttons`: bit 0 barrel button (same as type 1's +0x40), bit 1 second barrel button, bit 2 squeeze (Apple Pencil Pro), bit 3 double-tap (a 100 ms pulse). |

- **Running totals and event numbers** make loss harmless: the sender moves the pointer by the difference to the
  last totals it saw, and applies key events whose number is newer than the last it applied (u16, wrap-around).
  The receiver repeats each key event in every datagram for 300 ms (at most 32 events); `held` heals the rest: the
  sender releases a key it holds that is not listed, but presses none from it. Key repeat is the sender's own.
- **Gamepad buttons**: bit 0 A (south), 1 B (east), 2 X (west), 3 Y (north), 4 back/select, 5 guide, 6 start,
  7 left stick, 8 right stick, 9 left shoulder, 10 right shoulder, 11 D-pad up, 12 down, 13 left, 14 right (the SDL
  order).
- **When.** A datagram goes out on every change, at once (the newest state replaces one not yet sent: no queue).
  While anything is held or moving (a contact, a button, a key, a gamepad off centre) the state is sent again every
  50 ms, and three more times after everything is let go. Each datagram carries every record of a device used in
  the session (several gamepad records when several are plugged in).
- **The pen.** Record 1 keeps the stylus's position, pressure, tool, button and hover flag; record 5 carries the rest
  for the contacts of type 1 that are a stylus or eraser. Senders that do not know type 5 skip it (unknown types are
  skipped already).
- **The sender's watchdog.** No datagram for 500 ms while something is held: everything is let go (the Wi-Fi went,
  the receiver crashed). A datagram from another address or port, with a wrong token or before the grant, is dropped.
- The token keeps out a blind injection on the LAN. It reaches the sender over the control channel, which is TLS on
  the TLS port (section 3a) and in the clear only on the plain port of older senders; a version-0 datagram itself
  is readable on the LAN, token and keys typed alike. Sealed input (below) closes that.

**Sealed input (version 1).** Input in the clear lets keystrokes typed on the receiver (passwords) cross the LAN
readable. With sealed media (a `key` in `ready`, section 4) input is sealed too:

- A receiver that can seal input lists `"input_sealed":true` in its welcome. The sender says it takes sealed input in
  its grant, `"sealed":true`, only when the receiver's welcome lists `input_sealed` and the session has a `key`.
- A receiver that sees `"sealed":true` sends **version 1** datagrams: the 20-byte header as above (kind 3, version 1,
  reserved, sequence, time, token), then the records sealed with AES-128-GCM under the session's media `key`, then
  the 16-byte GCM tag. Nonce (12 bytes): `0x83 | 0 0 0 | input packet sequence (u32, big-endian) | 0 0 0 0`. Media
  nonces start with the media kind 1…3 (section 4, "Sealed media (v1)"); 0x83 (high bit = receiver → sender, low
  bits = input) can never equal one under the same key, and the input sequence never repeats within a session.
  AAD: the 20-byte input header exactly as sent (version byte = 1). A datagram that does not open is dropped (it is
  not counted for the 500 ms watchdog).
- A sender that granted `"sealed":true` drops version-0 datagrams in that session (no downgrade) and drops a
  version-1 datagram whose tag does not verify. A receiver that did not see `"sealed":true` (an older sender) sends
  version 0 as before. An older receiver ignores the unknown grant field and sends version 0: a sender that wants
  sealed input would then get nothing usable, hence it asks only a receiver whose welcome lists `input_sealed`.

Known vector (checked with Java's and Node's (OpenSSL) AES-GCM; the Android receiver's `InputSealedTest`):

```
key      000102030405060708090a0b0c0d0e0f
header   03 01 0000 00000000 00012345 0123456789abcdef       kind 3, version 1, sequence 0, time 0x12345, token
records  01 09 01 00 42 8000 4000 c000                        touch: 1 contact, id 0, stylus + button, x, y, pressure
         05 0c 01 00 0d 0bb8 fc18 0000 0000 01                pen: id 0, valid tilt|distance|buttons, tilt x 30.00°,
                                                              tilt y −10.00°, rotation 0, distance 0, barrel button
nonce    83 000000 00000000 00000000
AAD      the header (20 bytes)
sealed   eec1a2af2f230475c0202de8e605a11d332331b6da28a45621
tag      508ed90b0203a282fcd9665ec82e2f92
datagram 0301000000000000000123450123456789abcdef eec1a2af2f230475c0202de8e605a11d332331b6da28a45621
         508ed90b0203a282fcd9665ec82e2f92
```

**The pen on each platform** (record 5):

- Receivers. iPad + Apple Pencil: `force`/`maximumPossibleForce` → type-1 pressure; `altitudeAngle` +
  `azimuthAngle(in:)` → tilt x/y (tiltX = atan2(cos(az)·cos(alt), sin(alt)), tiltY = atan2(sin(az)·cos(alt),
  sin(alt)), in degrees × 100; check the sign against the picture's axes); `rollAngle` (iPadOS 17.5+, Pencil Pro) →
  rotation; hover (UIHoverGestureRecognizer, `zOffset` on iPad Pro M2+/M4) → type-1 hover flag + distance; squeeze
  and double-tap (UIPencilInteraction) → buttons bits 2/3. Coalesced and predicted touches: send the newest real
  sample each datagram, but use coalesced samples so no stroke detail is lost between datagrams (send at the display
  rate, 120 Hz on ProMotion, or every change). Android: MotionEvent `AXIS_TILT` + `AXIS_ORIENTATION` → tilt x/y;
  `AXIS_DISTANCE` → distance; `BUTTON_STYLUS_PRIMARY`/`SECONDARY` → buttons. Mac receiver: a Wacom-style tablet's
  NSEvent tilt/rotation if one is used in the window.
- Senders. Linux luchd (uinput pen device): `ABS_PRESSURE`, `ABS_TILT_X`/`ABS_TILT_Y` (with resolution so −90…90°),
  `ABS_DISTANCE`, `ABS_WHEEL` or `ABS_Z` for rotation (whichever libinput maps to tablet tool rotation; libinput uses
  `ABS_Z` for rotation on the Wacom Art Pen: check), `BTN_TOOL_PEN`/`BTN_TOOL_RUBBER`, `BTN_TOUCH`,
  `BTN_STYLUS`/`BTN_STYLUS2`; a proper `INPUT_PROP_DIRECT` tablet so GNOME/KDE treat it as a pen (libinput tablet
  tool), mapped to the shown monitor/window area; pressure over the full 16-bit range, not 4095. Mac sender: CGEvent
  tablet pointer/proximity events (kCGTabletEvent… pressure, tiltX/Y −1…1, rotation) so Krita, Affinity and
  Photoshop see a real pen. Windows sender: `InjectSyntheticPointerInput` with `PT_PEN` (pressure 0…1024,
  tiltX/tiltY −90…90, rotation 0…359, `PEN_FLAG_BARREL`/`ERASER`, hover via `POINTER_FLAG_INRANGE` without
  `INCONTACT`).

**On the receiver** (Android): *direct* mode puts a touch where it is seen (real multitouch, the stylus with its
pressure, and record 5 from `AXIS_TILT` + `AXIS_ORIENTATION` as tilt x/y, `AXIS_DISTANCE` scaled to its range as
distance, `BUTTON_STYLUS_PRIMARY`/`SECONDARY` as buttons; Android has no barrel rotation); *touchpad* mode moves the pointer by finger motion (`rel`), a tap clicks, a two-finger tap right-clicks, two
fingers scroll (`wheel`, smooth), a tap and then a drag holds the left button. A mouse is captured (Android 8+) and
sends relative motion, so only the sender's cursor (in the picture) is seen; before Android 8 its position goes as
`x`/`y`. A three-finger tap opens the receiver's own panel, where the mode is chosen.

Not covered (yet): a phone as the controller of a TV session (the reverse direction), input from the web receiver,
and an Android sender obeying input (it would need an accessibility service).

## 4j. Latency lab

To measure photon-to-photon latency a person films the computer's screen and the TV in one shot with a phone at
240 fps (luch-linux, `docs/latency-lab.md`). The computer shows a pattern that counts its refreshes; the TV shows it
mirrored and draws a pattern of its own over the picture, so the camera also sees the TV's own refresh.

```
sender   → {"t":"latency","on":true}           the receiver draws its pattern over the mirror screen
sender   → {"t":"latency","on":false}          and takes it away
```

- The receiver lists `"latency"` in `modes` (welcome). The flag holds for the sender that sent it, also when it comes
  before `start` or between sessions, until `"on":false` or that sender's control connection closes. No answer.
- While it is on, the receiver hides anything it draws in the top left corner (the statistics): the computer's
  pattern comes out there.

**Pattern.** In units of the QR code's side `S`, the QR code's top-left corner at (0,0), y down; the reference is
`luch-latency/src/pattern.rs` in luch-linux.

| Part | Where |
|---|---|
| White box | x −0.15 … 1.55, y −0.15 … 2.2 |
| QR code (without its quiet zone; the box gives it one) | 0 … 1 both ways |
| Cells 0–6 | row y 1.15 … 1.55, cell `i` at x 0.2·i … 0.2·(i+1) |
| Cells 7–13 | row y 1.65 … 2.05, cell `i` at x 0.2·(i−7) … 0.2·(i−6) |

Cell 0 is always white, cell 1 always black; cells 2–13 are the bits of the Gray code `g = c ^ (c >> 1)` of the
12-bit counter `c`, highest first, black for 1. The counter goes up by one per refresh of that screen, and by more
when a refresh was missed (it is a clock: `round(Δt / period)`), modulo 4096. A big decimal counter for people may be
drawn outside the box.

The QR code is byte mode, error correction L, the smallest version that holds the text, mask 0; its text is
`LUCH1;R;key=value;...` (values without `;`, empty ones left out):

| Key | Receiver |
|---|---|
| `v` | app version |
| `mo` | manufacturer and model |
| `a` | Android version |
| `d` | video decoder in use |
| `dm` | display mode, `WxH@Hz` |
| `hz` | refresh as measured by the receiver's frame callbacks |
| `s` | the picture surface, `WxH@HzHz` |
| `g` | `1` when the low-latency display mode was asked for |

The receiver draws its pattern with `S` = 0.3 of the screen's shorter side (its height on a TV; the width on a phone
held upright, where the height would push the box off the screen), the box 0.03 of that side from the right and
bottom edges. The sender's page (`LUCH1;S;...`) puts its own at the left with `S` = 0.38, so on a 16:9 TV the two
never overlap, whatever the computer's screen shape.

## 4k. Sync: several devices, one time

A sender can play to a group: a TV for the picture and another receiver as its speaker, or several TVs and speakers
at once. Every device presents each frame at `pts + D` on the sender's clock; D is the same for all and comes in every
packet, so a change of D hits the same frame everywhere. The design and its numbers: luch-linux
`docs/research/sync-multiroom.md`.

```
receiver → welcome adds "sync":{"v":1,"clock":true,"probe":true,"mic":false}
sender   → start adds  "group":{"id":"<uuid>","timeline":<u32>,"role":"video"|"audio"|"both",
                                "mode":"interactive"|"watch","tolerance_ms":20,"offset_ms":<signed>}
receiver → stats adds  "clock":{"err_us":N,"skew_ppm":F,"rtt_us":N},"need_ms":F,"sync_err_ms":F,
                       "out":{"audio_ms":F,"audio_src":"timestamp"|"head","video_ms":F,"route":"builtin"|"hdmi"|
                              "hdmi_arc"|"bluetooth"|"usb"|"line"|"other"|"unknown","video_pts_ms":F,
                              "video_err_ms":F,"audio_resyncs":N,"audio_concealed":N}
                       (out.audio_concealed: lost sound frames stood in for, section 4; in every session with sound)
sender   → {"t":"offset","ms":<signed>}       this receiver's own correction, at once (a slider, a calibration)
```

- **Only with a group.** A receiver asks for the clock only when `start` has a `group`; a sender without one never
  sees a kind 3 packet. A sender writes D > 0 only to receivers whose welcome has `sync`; older receivers read the
  header as before and play at once. Packets with D = 0 are presented as soon as possible, as before, also in a group.
- `role`: what this receiver presents; the sender sends only those streams. `offset_ms` (positive = later) is this
  receiver's own correction, kept by the sender per receiver and output route. `timeline` is a random number per sender
  pipeline; flags bit3 marks the first packets after its pts base restarted.
- **Clock (kind 3).** The receiver sends requests to the address and port the media comes from, on the audio socket
  when it has one, else on the video one: 16 requests 30 ms apart at the start, then 4 a second, a burst again after
  3 s without a reply. The 24-byte header has kind 3, `seq` = the request's number, `pts` = the low 32 bits of t1,
  `length` = the payload's bytes; the payload is big-endian:

  ```
  request (receiver → sender)          u64 t1                 receiver µs, its monotonic clock
  reply   (sender → receiver, bit4)    u64 t1, u64 t2, u64 t3  t2 received, t3 sent: the pts clock, µs, 64-bit
  ```

  The sender answers every request it can parse at once, on the same socket, and keeps no state. Its pts clock is the
  one the media's pts are on (pipeline running time), in full 64 bits; a receiver unwraps the header's 32-bit pts to
  the value nearest its estimate of the sender's clock now.
- **Stats.** `clock.err_us`: half the best round trip plus the fit's residual. `need_ms`: what D must at least be for
  this receiver: p99 of its packets' lag behind their pts over the last seconds, plus its own output path, plus 3 ms.
  `sync_err_ms`: the median of presented − due over the last second (the sound's when it plays sound, else the
  picture's; `out.video_err_ms` is the picture's). `out.audio_ms`: arrival (scheduled: decode plus the track) to the
  ear, from `AudioTrack.getTimestamp` (`audio_src` `timestamp`) or the playback head and a 20 ms guess (`head`);
  `out.video_ms`: decoder input to the display, from the render callbacks (none before Android 6, and some 6.0 and 7.x
  systems never call them: decode time plus a refresh period there, and no `video_pts_ms` or `video_err_ms`);
  `out.video_pts_ms`: pts to the display, what an interactive sender waits the sound for.
- **D.** Watching: one D for all, the largest `need_ms` plus 2 ms, at least 150 ms; it rises at once and falls by 1 ms
  a second after 30 s well below. Interactive: the picture at once (D = 0 on video packets) and the sound at the later
  of its own need and the TVs' `video_pts_ms`; only a speaker slower than the picture plus `tolerance_ms` holds the
  picture, by the excess.
- **Calibration.** What the platform cannot see (an ARC soundbar's DSP, a projector's processing) is measured by
  sound: during a group session each member plays 2–6 kHz log sweeps, one at a time, the sender's microphone
  records, and the sender sets `offset` so that all arrive together.

  ```
  sender   → {"t":"probe","id":"..","at":<pts µs>,"signal":"sweep","f0":2000,"f1":6000,"ms":200,"n":4,
              "gap_ms":500,"gain":0.3}
  receiver → {"t":"probe_done","id":"..","played":[<sender µs> ×n],"src":"timestamp"|"head"}
             or {"t":"error","for":"probe","id":"..","code":"not_playing"|"probe_off"|"not_synced"|"late"|
                 "bad_request","detail":".."}
  ```

  - `at` is a pts of the audio stream: sweep i is put into the scheduled sound at pts `at + i·(ms + gap_ms)·1000`,
    replacing the program sound (crossfaded over the sweep's own 5 ms raised-cosine fades), at `gain` of full scale
    (at most 0.5). So it is heard like the program sound of that pts: at `local(pts + D) + offset`, D the audio
    packets' own. Leave room: `at` must still be ahead of what the receiver has written (D plus a little), else
    `late`; more than 30 s ahead is `bad_request`.
  - `played[i]`: the sender's µs at which sweep i's first sample reaches the DAC by the receiver's own reckoning when
    it was written (the track's timestamps, `src` `timestamp`; or the playback head and a 20 ms guess, `head`: trust
    it less), offset included: about `pts + D + offset`. `probe_done` comes once the last sweep has been heard.
  - The sender takes `c = median(heard − played)` per receiver (all `n` sweeps trusted, within 0.5 ms): what lies
    after the DAC, plus the air and the microphone's own latency, which is the same for all. The offset already in
    use is inside `played`, so the result is absolute: the new `offset_ms = max(c) − c` for each receiver (luch-linux
    `offsets_from_heard`), sent with `offset`, not added to the old one.
  - Played only for the sender whose group session is playing here (else `not_playing`), when this receiver plays
    its sound (role `audio` or `both`, else `probe_off`), with the clock synced (else `not_synced`) and the sound
    running and not muted (else `not_playing`). A new probe replaces one still running; an ended session or sound
    that stops gives `not_playing`. `sync.probe` in the welcome: the receiver plays probes.
- **Receiver rules.** The sound plays at `pts + D + offset`: silence or a skip with 3 ms fades beyond 20 ms of error,
  below it single frames dropped or repeated at most 0.1 %; a chunk not there in time is stood in for, for its length,
  as a lost one is (section 4, audio: a fade to silence).
- **Sound format.** A group's sound is one stream, so it goes in a format every member that plays sound plays: the
  first in the first member's `hw.audio` that all the others list too, else that member's first (the others then get
  no `audio`). `audio/pcm` goes to the scheduled playout without a decoder and is played, timed and calibrated (the
  sweeps below) the same as decoded Opus. A
  picture is released at `pts + D + offset − P/2` (P the display period), so the VSYNC at or after lands on it.

## 4l. Waking another TV by Bluetooth

A TV in standby may have no network (XGIMI projectors turn Wi-Fi off): only its remote's power-key advertisement
wakes it, Bluetooth LE manufacturer data under MediaTek's company id `0x0046` (luch-linux `luchd/src/wake.rs`, learned
from the remote). A sender that cannot put that on the air itself (macOS lets an app advertise only a name and service
UUIDs) asks a receiver that is on and in Bluetooth range of the sleeping TV to send it:

```
sender   → {"t":"ble_wake","company":70,"data":"<hex>","ms":2000}
receiver → {"t":"ble_wake","ok":true}     once it has been on the air for ms
           or {"t":"error","code":"no_ble"|"not_allowed"|"busy"|"bad_request","for":"ble_wake","detail":"..."}
```

- The receiver lists `"ble_wake"` in `modes` only when it can send it: an LE advertiser, Bluetooth on and, on Android
  12+, "Nearby devices" (`BLUETOOTH_ADVERTISE`) granted. Like everything after `hello`, it is obeyed only from a
  sender let in (paired, or allowed on the TV).
- `company` must be 70 (`0x0046`): nothing else is relayed. `data`: the bytes after the company id, 2 to 20 in hex
  (with the flags and the service they must fit one legacy advertisement). `ms` is cut to 100–5000; left out, 2000
  (about one press of the remote).
- What goes on the air is luchd's advertisement: connectable, discoverable, service UUID `0x1812` (HID) and the
  data, ten times a second at high power. luchd also sets the keyboard appearance `0x03c1`; Android has no public call
  for an advertisement's appearance, so the receiver's goes without. Its own card (1c) is off the air meanwhile.
- One at a time: another request while one is on the air is `busy`. `not_allowed`: the sender is not let in, or this
  device lacks the Bluetooth permission (never asked for because of a network message: the status screen asks once).
  `no_ble`: no adapter, Bluetooth off, or the advertising failed. An older receiver answers `unknown` (section 3).

## 4m. Direct: Bluetooth LE, then a Wi-Fi Direct group

The last rung, for a sender and a TV with no network between them (a guest Wi-Fi that keeps clients apart, no common
LAN): the request goes over Bluetooth LE, the receiver makes a Wi-Fi Direct group (a soft access point,
`DIRECT-xy-…` with a WPA2 passphrase), and the sender joins it as an ordinary Wi-Fi network (macOS has no Wi-Fi
Direct; Linux could, but a plain client is the same on both). Then everything is plain Luch over that network.

1. **The card.** A receiver that can do it puts its L2CAP PSM in the card (1f) and advertises it connectable.
2. **The channel.** The sender connects over LE to the advertiser and opens an L2CAP connection-oriented channel on
   that PSM (Android `listenUsingInsecureL2capChannel`, API 29+; macOS `CBPeripheral.openL2CAPChannel`; BlueZ an
   L2CAP LE socket). No Bluetooth pairing: the link is not trusted.
3. **On it: the TLS control channel, byte for byte** (sections 3, 3a): TLS with both certificates, the pins, the
   6-round code check, hello and welcome, JSON lines. The hello carries `"via":"ble"` and `"want":["direct"]`. An
   unpaired sender pairs with the code on the TV, and that is the person's yes for its first request on that
   connection; a paired one is asked on the TV every time: "Linux Laptop wants to connect directly (Wi-Fi Direct).
   The TV keeps its own Wi-Fi if it can." Allow / Deny. Over this channel only `hello`, `ping`, `pong`, `bye`,
   `error` and `direct` are taken; anything else is `not_allowed` (nothing is shown over Bluetooth). The receiver
   knows the channel by itself (`via` is for logs): refusal limits count against the Bluetooth device, and a
   receiver that bridges the channel to its own TLS port on loopback gives it no trust of loopback.
4. **The request**, after the welcome:

```
sender   → {"t":"direct"}
receiver → {"t":"direct","ssid":"DIRECT-xy-Luch-abcd","pass":"<8..63 chars>","freq":<MHz or 0>,
            "addr":"192.168.49.1","port":<plain control port>,"tls_port":<TLS port>}     once the group is up
           or {"t":"error","for":"direct","code":"denied"|"no_p2p"|"not_allowed"|"busy"|"timeout","detail":"..."}
```

   `denied`: Deny or Back on the TV, or the same sender (key or Bluetooth device) was denied in the last 10 minutes.
   `no_p2p`: no Wi-Fi Direct, Android before 10, Wi-Fi off, the group could not be made, or the permission is missing
   (the detail says which). `not_allowed`: not over TLS. `busy`: the TV is asking about another sender's request
   or anything else (a pairing, a takeover), or Wi-Fi Direct is busy with something else. `timeout`: nobody answered
   in 60 s, or the group did not come up in 20 s.
   The welcome lists `"direct"` in `modes` only when the receiver can make a group; a request also works over TLS on
   the LAN. An older receiver answers `unknown` (section 3).
5. **The group.** Made on demand with a fresh random name (`DIRECT-xy-Luch-abcd`) and passphrase (16 letters and
   digits) on 5 GHz when the chip can, else on any band; if the system takes no name of ours it makes its own and
   that is handed out as it is. One at a time: a request while one is up gets the same group, after its own Allow. It
   stays while any connection to the receiver over it is open, and 2 minutes after the last one ends (or after it was
   handed out, if nobody came); then it is removed. The TV keeps its own Wi-Fi where the chip can do both.
6. **Then.** The sender keeps the Bluetooth channel only until it has joined; it connects to `addr:tls_port` with
   the same pin, as to any receiver, and everything (mirror, cast, groups, input) is as usual. Afterwards the sender
   goes back to the Wi-Fi it was on. Senders offer it as the last rung of the find ladder, and only after asking:
   it takes the computer off its Wi-Fi.

Android: the L2CAP server needs Android 10 and, on 12+, "Nearby devices" (`BLUETOOTH_CONNECT`); the group needs
"Nearby Wi-Fi devices" (`NEARBY_WIFI_DEVICES`, `neverForLocation`) on 13+, and the location permission on 10–12.
They are asked for once on the status screen, never because of a request. The group's own address is never put in
the card or used for discovery.

## 4n. The TV asks for a computer's screen

The other way round from everything above: the person is at the TV and wants a computer's screen on it ("Show this
computer's screen"), like picking a laptop from the TV's remote. The TV only asks; the sender decides and, on yes,
starts its usual mirror (section 4) over its own control channel. Nothing is ever shown without the sender's person
saying yes, except for a TV they told to be let in always.

1. **Who can be asked.** A sender that takes requests says `ask=<port>` in its `_luchsrc._tcp` TXT (1a): a TLS port,
   any number. The TV lists the senders it sees there; one whose `id` it paired with (section 3a) can be asked, the
   others are listed as needing a pairing first (show something on this TV from that computer once).
2. **The channel.** TCP from the TV to that port, TLS 1.2 or 1.3, both sides with the certificate they pair with (the
   TV's receiver certificate, the sender's own). Each side checks the other's fingerprint against its pin: the TV the
   one it paired under the sender's `id`, the sender the one it pinned for the receiver the request names. No plain
   port: a request is never taken without TLS. The TV binds its socket to the interface the sender was found on
   (section 2); the sender listens on all of its IPv4 interfaces (luchd: port 47804, else any free one). One JSON
   object per line, as section 3. A first line that is neither `screen_request` nor `report_started` (6d) is answered
   `{"t":"error","code":"unknown","for":"<t>"}` and closed; a TV reads that, as any `error`, as `unavailable`.

```
receiver → {"t":"screen_request","id":"<receiver uuid>","name":"Living room TV","app":"luch-android/0.5.3"}
sender   → {"t":"screen_answer","answer":"asking"}                 the person is asked (only when they are)
sender   → {"t":"screen_answer","answer":"yes"}                    or "yes" with "remembered":true, nobody asked
         or {"t":"screen_answer","answer":"no","reason":R,"retry_s":N,"detail":"..."}
```

   The sender closes after its answer. The TV closing first (Back while waiting) withdraws the request: the
   question goes away on the sender. `R`: `denied`, `never`, `not_paired`, `busy`, `timeout`, `dismissed`,
   `unavailable` (schema `screen_answer`; an unknown reason is shown by its detail). The sender answers
   `not_paired` when the certificate is none it pinned or is pinned under another receiver than the request's
   `id`; it then shows nothing to its person and keeps nothing. The TV checks the sender's certificate before it
   sends anything: against every key it paired with under that sender's `id`. Names are shown as one line of at
   most 200 characters, never as markup. A yes goes out before the mirror starts: a mirror that then fails shows on
   the TV as one that did not come.
3. **The answer, per TV**, a setting on the sender for each paired TV:

| Setting | A request is |
|---|---|
| Yes after the first yes (default) | asked about with Allow, Allow always and Deny; once Allow always was chosen, yes at once (`remembered`) |
| Ask every time | asked about with Allow and Deny |
| Never | `no`, `never`, without asking |

   Allow is a yes this time; Allow always also remembers it for this TV (the setting stays the default, now
   answered); Deny is `denied`. The question waits 60 s (`timeout`); closed without a button it is `dismissed`.
   Allow always is kept with the certificate it was given under: the TV paired again under its id with another key
   is asked again. Forgetting the TV's pairing forgets its setting.
4. **Limits** (on the sender, per TV by its certificate): one question at a time for all TVs (another is `busy`,
   `retry_s` 30); at most 5 questions per TV in 10 minutes (then `busy`, `retry_s` the seconds until fewer than 5
   are left in the window: until the 5th newest is 10 minutes old); after 3 Denies from one TV within an hour, that
   TV gets `denied` without a question, `retry_s` until the 3rd newest Deny is an hour old. A remembered yes and
   `never` are not counted. At most 16 connections at once (4 from one address), each with 5 s for the handshake
   and the request together. A request while this sender already shows its
   screen on that TV is `yes` at once and starts nothing new.
5. **While showing.** A sender that started showing because a TV asked says so where its person sees it (a
   notification or its menu: "Living room TV is showing this screen", with Stop) for as long as it shows.
6. **On the TV.** The list of senders, then "Asking Linux Laptop..." with Cancel; on `asking`, "Waiting for the
   answer on Linux Laptop"; on `yes`, "Linux Laptop is starting" until its mirror comes (20 s, then "Linux Laptop
   did not start"); on `no`, the reason in words (`retry_s` as a time).

Which senders take requests is in `luch-parity` (`spec/screen_request.json`: the answers to every setting, limit
and pairing, the same on every sender).

## 5. What the receiver can do (`hw`, `bench` in welcome)

`welcome` also carries:

- `hw`: read from the hardware, instant. `video`: per MIME type with a hardware decoder, `decoder`, `max` (WxH),
  `1080p60`, `1080p120`, `2160p30`, `2160p60`, `10bit`, `low_latency` (booleans). `audio`: the sound formats the
  receiver plays, best first: first the two a session's sound may come in (section 4), then every other MIME type it
  has a decoder for (for cast media, 4b; a session never sends those). `audio_red`: true when it reads redundant
  copies in sound packets (section 4, audio). The Android receiver lists
  `["audio/opus","audio/pcm",...]`: Opus first, a twelfth of PCM's bits over Wi-Fi; `audio/opus` only with a decoder for
  it. Its "Sound format: PCM" setting puts `audio/pcm` first, for a person who wants no codec. A receiver without
  Opus (the iOS app) lists `["audio/pcm"]`. A welcome without the list is from an older receiver: it plays Opus only. `display`: `modes` ("WxH@Hz"), `hdr` (the HDR formats the screen shows: `hdr10`, `hlg`, `hdr10plus`, `dolby_vision`, or Android's number for one not named yet; `[]` for none; an older Mac or Windows receiver's Boolean: `true` reads as `["hdr10"]`, `false` as none), `game_mode` (minimal post-processing / ALLM). `device`: a snapshot
  of `battery`, `charge_mah`, `charging`, `thermal`, `power_save`, `interactive` when available.
  `display` also carries `current` (rotated WxH@Hz), `rotation` (degrees), `refresh` (Hz), `type` (tv/tablet/phone)
  and `density` (pixels per Android dp at `current`, 2.4375 on a phone drawing at 1080x2404): a sender that draws a
  desktop for a phone or tablet makes it that many times smaller in points, the size of the phone's own apps.
  `output` (WxH@Hz, turned like `current`) is the mode the screen really runs at. Many TVs draw their menus at
  1920x1080 and scale them up to a 3840x2160 panel: `current` is then `1920x1080@60` and `output` `3840x2160@60`.
  The picture is a video plane, not the menus, so it is shown at every pixel of `output`. Only the Android receiver
  sends it (Android 6+); the iOS, Mac and Windows receivers, luch-recv and the web receivers do not, and a welcome
  without it is read as `output` equal to `current`. Every sender (luchd, luch-win, the Mac app) aims at it by one
  rule, and parity's `spec/screen.json` holds them to it:

  1. Sizes and modes (`current`, `output`, a decoder's `max`) are `WxH` or `WxH@Hz`, the rate optional and not
     read, `x` or `X` between, both sides whole numbers above 0; anything else counts as not said. Without a
     `current` that reads, `output` is not taken.
  2. Sides are compared long side first, so a phone's mode in its natural orientation still matches.
  3. The same shape within a percent: |oL·cS − oS·cL| · 100 ≤ oL·cS (o: output, c: current, L/S: long and short
     side). Another shape would put bars into the picture.
  4. Fitted, its shape kept and never enlarged, into 3840x2160 and into the sender's own screen in pixels (never
     more pixels than the sender has: a bigger picture would be scaled up there and down here), even sides. The
     `2160p` flags vouch for 3840x2160 only, so a 5K or 8K panel gets UHD in its own shape. Integer arithmetic: when
     it does not fit the box B, it becomes (BL, oS·BL/oL) if oL·BS ≥ oS·BL, else (oL·BS/oS, BS).
  5. Taken only when that is bigger than `current` on both sides, at no more than 60 frames a second, and when
     `hw.video[codec]` (the codec the picture goes in) says its decoder takes it: its `max` (either way round) holds
     it, and

     | size (long x short)         | over 30 fps    | up to 30 fps   |
     |-----------------------------|----------------|----------------|
     | more pixels than 1920x1088  | `2160p60` true | `2160p30` true |
     | up to 1920x1088             | `1080p60` true | `max` alone    |

     No entry for the codec, or one without `max`, takes nothing.
  6. Taken, it stands as `current` stands (upright when `current` is); else `current` is the size, as before.

  The size belongs to the codec: when an encoder refuses and the sender steps to another codec, the size is found
  again for that codec. H.264 encoded on the processor (the last resort) is never raised, and at most 1920x1080 in
  its shape. A frame rate lowered because the TV runs hot never raises the size: the size is judged at the rate the
  person chose. An extended desktop or virtual screen (the sender's own screen at the receiver's size) stays at
  `current`: 4K at scale 1 would make its text tiny. `type` is not read: a phone whose person lowered its
  resolution draws below its panel too, and its decoder's flags still have to vouch for the size.

- `bench`: measured, or `null` until done. Per video MIME type `{ms, p95, frames, decoder}` (or `{error}`): decode
  latency at 1920x1080, 60 fps, low-latency configuration, queueInputBuffer → output. `prefer`: the MIME type to
  encode for: the fastest measured decoder, with codecs within 0.5 ms of the fastest treated as tied, and AV1
  within 2 ms (the same picture in fewer bits is time saved on the network, and AV1 is wanted wherever both ends
  have it in hardware; a decoder further behind, like an MStar projector's at 15 ms to HEVC's 9.3, loses).
  Ties favour compression efficiency: AV1, HEVC, VP9, then H.264. This is decode latency only; the sender
  must account for its own encode latency and available encoders before choosing the stream codec.

The device fields are event-driven: the receiver caches them from system callbacks (a sticky battery
broadcast, screen on/off, power-save and thermal listeners) and repeats them in `stats` **only when they
change**. A sender must keep the last value it saw and must not assume the fields are present.

`battery` (percent) and `charge_mah` (milliamp-hours, when the device exposes a charge counter) are sent
with a hysteresis: only when the counter moved by 100 mAh (or 3 percentage points if there is no counter).
A device without a battery (Android's `EXTRA_PRESENT` false: most TVs on mains power, which still report a level)
sends no `battery` at all. `charging` means on power: plugged in whatever the battery's status says (full, "not
charging"), or no battery. A sender counts the device on battery only with `battery` present and `charging` false.
`charging` is sent immediately when the cable goes in or out, and `thermal`, `power_save` and `interactive`
on every change, all in the same `stats` line that already flows once a second.
`thermal_headroom` in `stats` (and `headroom` in `hw.device`) is optional and cached for ten seconds:
0 means low thermal load, 1 means the severe throttling threshold, and values can exceed 1: higher is hotter.
The device counts as hot at 0.7 or higher, or at a thermal status of moderate or worse; senders use the same rule.

**Watching the device is opt-in.** The receiver reports the fields above to every sender (reporting costs nothing),
but shows its heat badge (🔥 in a corner over the picture) only in a session whose `start` carried
`"watch_device":true`. Missing or false means no badge, which is what older senders get. Senders keep it off unless
their person turns on "Watch the TV's heat", and with it off say nothing about the TV's heat, nor warn
about its battery, in their menus and status lines (numbers in a details view or a command's raw stats are fine; the
battery's level next to the TV's name is shown whenever it is below 100%, section 4e).

The receiver measures by itself after install, an app update or a firmware update, and at a sender's first hello
when there is no result yet, but only while nothing plays (a video would lose its decoder); then it sends
`{"t":"bench_result", ...same fields...}` to every connected sender. `{"t":"bench"}` measures now (answered with
`bench_result`, or `{"t":"error","code":"busy","for":"bench"}` during a session).

- `image_types`: the picture formats `photo` shows here, each checked with a sample (section 4a).
- `sdk`: the Android API level (21 = Android 5.0 ... 34 = Android 14).
- `limits`: `{"audio_latency_ms":N, "limits":[...]}`, what works worse here than on Android 8.0+, for the sender to
  show and to pick modes by. `audio_latency_ms` here is how long the sound will trail the picture (about 20 on Android 7+), what
  `audio_after_video_ms` in stats measures; not the stats' `audio_latency_ms` (arrival to ear).
  Limits: `audio_lag` (Android 5 and 6: the audio buffer cannot be cut; offer no sound, lagging sound or `sync`),
  `decoder_low_latency` and `game_mode` (before Android 11: no low-latency decoder flag, no minimal post-processing
  request to the display), `wifi_low_latency` (before Android 10), `hdr_info` (before 7: HDR support unknown),
  `display_modes` (Android 5: only the current display mode is listed). Unknown limits are to be shown as is.

Senders send their sound in the first format of `hw.audio` that they can send (`audio/opus`, `audio/pcm`); with no
list, `audio/opus`; when they can send neither, no sound. A sender may let its person choose (the Android app's
"Sound format: Auto / Opus / PCM"): a chosen format is sent when the receiver lists it, else Auto's. For a group see
4k.

Senders: encode `bench.prefer` when they can, in hardware for AV1 (a software AV1 encoder is too slow for a screen);
else the first of AV1, HEVC, H.264 that is in `decoders` and that they can encode; else `video/avc`. With no
`bench` yet the same order applies, so two ends with AV1 in hardware use it. On Android 5 the AVC decoder may only
take the Baseline profile (emulators do; real TVs usually decode High in hardware): the bench then reports an
error for `video/avc` and prefers another codec.

## 6. Crash and error reports

The receiver keeps reports of its crashes and of failures the person will have noticed (no decoder, a decoder that
keeps failing, the picture or the sound stopping on an error): at most 10, a repeat of the same failure only counting
up. It hands them only to a sender that asks with `"reports"` in the `want` of its hello, right after the welcome; an
older sender never sees them. The receiver forgets a report once the sender says it has it.

```
receiver → {"t":"reports","items":[{
              "id":"<uuid>", "kind":"crash"|"error", "time":<ms since 1970>, "last_time":<ms, on repeats>, "count":N,
              "what":"<exception or failure>", "thread":"luch-video", "stack":"<Java stack trace, at most 8 KB>",
              "details":{"codec":"video/hevc","width":1920,"height":1080,"fps":60,"decoder":"..","audio":true,
                         "frames_in":N,"rendered":N,"lost":N},
              "app":"0.2", "android":"14", "sdk":34, "device":"<manufacturer> <model>", "hardware":"<board>",
              "signature":"<what tells two failures apart>"}]}
sender   → {"t":"reports_taken","ids":["<uuid>",...]}
```

A report holds no logs, no addresses (IPv4 and IPv6 in messages and stack traces become `<ip>`), no device name
given by the person and no sender names. The sender decides what to do with it: luchd shows it to its user and offers
to file it as an issue. Sending reports to a server must stay opt-in on the sender's side. The log is not part of a
report: it comes only when a person asks for it on the sender (6a).

## 6a. Logs

Each device keeps a log of its own: Luch's lines only, never the system's, in at most 2 × 1 MB (Android:
`luch.log` and `luch.log.1` in the app's files; a line is `2026-01-31 20:15:02.123+0100 I <thread>: <text>`). It
holds what explains a problem: each session's start (the sender's `app`, codec, size, fps, then the decoder and the
low-latency keys it took), the stats every 5 s, decoder resets and errors, audio resyncs and underruns, pairing
outcomes. The receiver lists `"logs"` in `modes` (welcome) and hands its log to a sender that asks:

```
sender   → {"t":"logs","max_kb":1024}                  the last max_kb of the log (default 1024, at most 2048)
receiver → {"t":"logs","part":i,"parts":n,"gz":"<base64>"}     part counts from 0: i = 0..n-1, n ≥ 1, in order
        or {"t":"error","code":"not_allowed","for":"logs"}
```

The gzip of the log's text (whole lines, oldest first) is cut into slices of 36 KiB, so each `gz` is at most 48 KiB of
base64 and every line fits the 64 KiB limit; the sender decodes each `gz`, joins the bytes in `part` order and gunzips.
An empty log is one part. Only a sender that is let in gets it, the same rule as for a session: paired over TLS, or
allowed on the TV for this connection (section 3a); not over Bluetooth. Nothing shows on the TV: a sender making a
report says `"want":["logs","reports"]` in its hello, and a connection that wants nothing else gets no "connected"
toast and is not listed as connected (only an unpaired sender still goes through the pairing, so a report asks only
receivers it has paired with).

Unlike a crash report (6) the log has addresses and names in it, and is not scrubbed: the sender must see which
address and which name a line is about to make one report out of several devices, and it hides them all in one
pass, stable across the files, when the person ticks "Hide addresses and names" (on by default). That is safe
because nothing asks for a log by itself: a sender asks only when a person makes a report on it ("Report a
Problem…", `luchctl report`), and the file it writes goes nowhere until that person sends it. The receiver gives the
log only to a sender it already lets show its screen, which can see far more than the log says. A phone or a TV can
make the same file itself: its status screen's "Report a problem" shares its own log, `about.txt` and kept crash
reports through the share sheet (or saves it in Download/). A phone showing its screen on a receiver asks that one for
its log with `{"t":"logs"}` over the same session's connection, already let in; it opens no new connection for a
report, as that would be asked about on the TV.

## 6b. Problem reports: the files that go with one

A report the person sends to the developers ("Send", on any device) is one GlitchTip event (Sentry's envelope, a
new event id for each send: GlitchTip keeps the first event of an id and drops a second). GlitchTip throws Sentry
`attachment` items away, so the report's files (a voice recording, a logs zip, a phone's video or screenshots) go
another way, the same on every device:

- **The report's id**: 32 lowercase hex digits, made when the report form opens; the person's number is `LUCH-` and
  its first 8 digits, upper case. Every event of that report (a send again, a computer joining it, 6d) carries it in
  the `report` tag.
- **Small files go in the event.** The files are taken in their order; each one goes into the event while those in
  it so far stay within **280 KiB (286 720 bytes) before base64**: base64 in `extra` under `file:<name>`, listed in
  `extra.attachments` (`name`, `mime`, `bytes`, `title`, `key`). `tools/report_files.py` writes them out again.
- **The others go to luch-files after the event**, the developers' upload service next to GlitchTip:
  `PUT <scheme>://<the DSN's host[:port]>/luch-files/<event id>/<name>` with `Content-Length` and the file's bytes as
  they are (`luch-files/README.md`, "Client contract"). The event lists them before they go, in `extra.uploads`:
  `{"name","mime","bytes","title","url"}`, and the tag `uploads` says how many. Each at most 200 MiB, at most 12 of
  them and 400 MiB per event; a file beyond that is left out and the person told which.
- **Names**: `[A-Za-z0-9._-]`, 1 to 80, not starting with a dot: any other character (code point) becomes `-`,
  leading dots are dropped (nothing left: `file`), a longer name keeps its last 80 characters (leading dots dropped
  again), a name already taken in the event gets `-2`, `-3`... before its extension (from its last dot). The same
  name in `extra.attachments` and `extra.uploads`. The tables for all of this are luch-parity's
  `spec/report_files.json`.
- **Asked first**: before each file over 1 MiB the sender asks luch-files `OPTIONS <same address>?size=<bytes>`
  (no body): any `2xx` means send it now; `405` or `501` (a service or proxy without it): send, and ask no more in
  this report; any other answer is taken as that file's answer below, as if the PUT had got it. After the PUT's own
  `429` or `503` its retry is the PUT again, with no question (each costs a request of the rate). Files of 1 MiB or
  less are never asked about. A refusal comes before luch-files reads a body, but a sender already
  writing a big one often cannot read it and sees a network error instead.
- **Retries**, per file: a network error, `400 incomplete`, `429` and `503` are sent again up to 4 times, after
  `Retry-After` (at most 60 s) or else 2, 4, 8 and 16 s; `403 event_unknown` (GlitchTip's queue has not taken the
  event yet) up to 4 times after 5, 10, 20 and 40 s; `409 exists` with the file's own `sha256` is done. Anything else
  fails that file; `event_unknown` after its retries, `event_expired`, `event_too_large`, `too_many_files` and
  `storage_full` leave the files after it out too. The report counts as sent once the event is in; the person is
  told which files did not go.

## 6c. Adding to a TV's report from a phone

A TV's report form shows a QR code (and its link) while it is open: `http://<the TV's LAN address>:<port>/r/<token>/`,
a small page served by the TV itself, on its local network only. On it the person writes, records their voice (the
browser's recorder where it has one, else the phone's own recorder app through a file input) and adds photos and
videos from the phone's gallery. What the page sends goes to the TV and joins the form there, as if added on the TV;
the TV sends it with the report (6b), so the page never needs anything of the developers'.

- The token is 128 random bits (base64url), made for that form and no other: it serves the page, takes text and
  files for that report, and nothing else. It dies when the form closes or the report is sent; a request with any
  other path or token is `404`, from an address that is not on the local network `403`.
- `GET /r/<token>/` the page; `POST /r/<token>/text` (UTF-8, at most 16 KiB) adds to "what went wrong";
  `PUT /r/<token>/file?name=<name>` with `Content-Length` adds a file (6b's limits: 200 MiB each, 12 and 400 MiB
  together; the TV keeps it in its cache until the form closes). `201` on success, else `400`, `411`, `413`, `415`
  (types: as luch-files takes) or `507` (no room on the TV) with `{"error":...}`.
- No other server is opened for it and nothing is listening once the form is gone.

## 6d. Computers joining a TV's report

When the person opens the report form on a TV, the TV tells the computers it has paired with that take requests
(`ask=` in their `_luchsrc._tcp`, 4n) and are on its network now, so the person can add to the report from there
("The TV Living room TV is reporting a problem: describe it here"). Over the 4n channel (TLS, both certificates
checked as there), the first and only line:

```
receiver → {"t":"report_started","id":"<receiver uuid>","name":"Living room TV","report":"<report id>","app":"luch-android/0.6.3"}
```

A sender whose ask port takes nothing else says `asks=report` in its TXT (1a): the TV lists it for no
screen request. The sender answers nothing and closes. It takes it only from a receiver whose certificate it pinned under that `id`
(else it closes, shows nothing and keeps nothing), once per report id, at most 5 per TV in 10 minutes, and shows a
notification that opens a small form: what went wrong (text) and files to attach. Nothing leaves the computer
without the person sending that form. Sent, it is the computer's own event (6b: its own event id, its own logs and
the files attached) with the TV's report id in the `report` tag, so the developers see both under one number
(`LUCH-` and the report id's start). The computer's event is its own because the TV's event does not exist until the
person sends there and a second event of one id is dropped; luch-files takes files for an event once it is in.
Which senders join is in `luch-parity` (`spec/report_started.json`).

## 7. Later versions (reserved)

Reed-Solomon FEC shards (the header already has room; parity shards are made over the sealed frame); pairing with a
code shown on the TV (done, section 3a); `media` (done, section 4b); `{"t":"photo",...}` (done, section 4a: a
sender-served link, no inline data); `{"t":"key","code":...}` from the TV remote back to the sender (next slide,
pause); sender-served links over HTTPS with the paired certificates; the mirrored screen's cursor drawn by the
receiver from capture metadata (`pointer` with `"style":"cursor"` and the cursor's image, luch-linux
`docs/presenting.md`); input from the receiver's keyboards, mice, gamepads and touch screen is section 4i.

## 8. Design: who may use a receiver, and why so

**Threats.** A LAN is not a trusted place: a café or hotel Wi-Fi, a flat with guests, a neighbour's laptop on a
shared mesh. Before v1, anyone there could connect to a receiver and show anything, set the volume, open apps and
put it to sleep; anyone who opened luchd's web receiver saw the laptop's screen after one press. Wanted: nothing
reaches the screen without its person saying yes once; afterwards nothing to do; no prompt spam; no extra latency.

**How others do it.**

- *Moonlight / Sunshine (GameStream).* Moonlight shows a 4-digit PIN; the person types it into the host (Sunshine's
  web page). The client sends a salt and its certificate; both derive an AES key from `SHA-256(salt | PIN)` and trade
  encrypted challenges signed with their certificates; then each pins the other's certificate and later sessions
  use HTTPS with client certificates and no PIN. The control stream (ENet) is AES-GCM with a per-session key given
  over HTTPS at launch, audio AES-CBC; video encryption is optional (Sunshine: off on the LAN by default, on for
  WAN), as encrypting it per packet costs weak clients. Weak point: someone in the middle who sees the exchange can
  try all 10^4 PINs offline against it.
- *Android TV Remote v2 (Polo).* TLS with a self-signed certificate on each side; the TV shows a 6-hex-digit code;
  the client proves it by a hash over both certificates' keys and the code (the first byte doubles as a check). Both
  then pin. The same offline weakness: one hash, 16 secret bits.
- *AirPlay.* "Allow access: everyone / same network / home members / password", plus a 4-digit code on the screen
  for a new device. Pairing is SRP-6a (a PAKE, as in HomeKit): a man in the middle gets one online guess, nothing to
  try offline; then Ed25519 long-term keys, verified on every connection (pair-verify).
- *Chromecast.* No pairing on a network: anyone on the LAN can cast; only the receiver is authenticated (a device
  certificate from Google). Abuse is known (casting to TVs on campus and hotel networks); guest mode with a PIN was
  removed. *Miracast.* Wi-Fi Direct with WPS push-button or PIN; TVs show "Allow / Deny / Always", keep allowed and
  blocked lists, and some just accept anyone (the neighbour-casts-to-your-TV complaints).

**What Luch takes.** TLS with self-signed certificates pinned on both sides (Moonlight, Polo, AirPlay's long-term
keys); a code shown on the TV and typed on the sender (all of them); a prompt that does not interrupt what plays and
a code only after Allow when something does (Miracast's question, without its full-screen dialog); refusal limits
and a global pace of prompts (what Chromecast lacks). The code check avoids the offline weakness of Moonlight and
Polo without a PAKE, which would need elliptic-curve arithmetic by hand in a receiver without libraries: the digits
are committed to and opened one at a time, the sender first, as Bluetooth's passkey entry does with bits, so a man
in the middle must guess digits online, once per code shown, under the refusal limits.

**Media.** The UDP stream keeps its latency: no per-packet crypto and no jitter buffer added. A frame is sealed as a
whole (one AES-GCM call over ~30 KB for 1080p, up to ~200 KB for an IDR) and opened when its last shard is in, which
is when it would be decoded anyway. Measured on emulators of an ARM Mac: Android 14, 82 µs to open a 30 KB frame
and 132 µs for 200 KB; Android 6.0, 12 µs and 65 µs; Android 5.0 (an older, slower Conscrypt), 0.46 ms and 3.0 ms. A frame is ~16 ms at 60 fps, and
an IDR comes only at the start and after a loss; a real TV's numbers are the ones that count (the on-device test
`openingAFrameIsCheap` logs them). ring on the sender seals faster still. Unlike Sunshine's default this also covers the LAN:
here the LAN is the place the stream must be safe in, and per-frame sealing makes it cheap. Media is taken only
from the control connection's address (a stranger's packets are dropped before any work), and a forged frame
costs one lost frame at most.

**Direct (4m).** Bluetooth only carries the same TLS channel, so pairing, pins and the code check are what keep a
stranger out, not the radio: the L2CAP link is unpaired and trusted for nothing, and the receiver counts refusals
against the Bluetooth device as it does against an address. The group's passphrase is fresh for each group and
goes only over that TLS channel to a sender let in; even a paired sender's request is allowed on the TV each time,
as it changes the TV's radio; the group goes 2 minutes after its last connection. Whoever joins the group still
meets the TLS port, so the passphrase alone gets nobody onto the screen.

**What is not covered yet.** Files, covers and relayed media that a receiver fetches from a sender (sections 4a,
4b, 4d, 4g) are plain HTTP on the LAN, protected by a random token in the path and by being served only to the
receiver's address. The receiver's own announcement is not authenticated (mDNS), so a first pairing trusts the
person to pair with the TV whose code they see.
