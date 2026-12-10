# Codec, size and quality

[Luch for macOS](../README.md) · [All docs](README.md) · [Docs portal](https://luch-stream.github.io/)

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
