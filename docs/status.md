# What works, what does not yet

[Luch for macOS](../README.md) · [All docs](README.md) · [Docs portal](https://luch-stream.github.io/)

## What works

- display mirroring with the cursor, H.264 and HEVC, a size that follows the client;
- receiving AV1 in hardware (M3 and later), H.264 and HEVC everywhere;
- codec choice by weighted grading, remembering what a real session measured;
- system audio (Opus, 20 ms frames), `OpusHead` before every IDR; raw 16-bit PCM in 5 ms frames for a receiver that
  lists `audio/pcm` before Opus or has no Opus decoder (the iOS app), or by the person's choice: Settings ▸ Sound
  Format (the default) and the receiver's own Sound Format, Auto / Opus / PCM, `luchctl audio format`; a choice the
  receiver does not play falls back to what it plays (said in the log), and a group agrees on one format;
- sound only (`luch sound`, "Sound Only (as a Speaker)" in the menu): the TV plays this Mac's sound and shows what plays;
- what plays (title, artist, album, cover, position) goes to the TV as `now_playing` during any session ([casting.md](casting.md));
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
- pairing and encryption ([pairing.md](pairing.md)): TLS to the receiver, its certificate pinned, every frame sealed;
- receiving: this Mac as a receiver too ([receiving.md](receiving.md)).

## Not yet

- gamepads from the TV: a virtual one needs a DriverKit HID driver (`com.apple.developer.hid.virtual.device`);
- a stylus's pressure: the stylus is the pointer, as a finger;
- a page for old TV browsers: this repository's earlier web receiver also served, over plain HTTP, a page that needs
  only MediaSource (it repackages H.264 into fragmented MP4 itself), sealed its messages with a key from a pairing
  code and showed a QR code; it is in the history before the merge (`Sources/LuchWeb`) and not yet carried over to
  the web receiver ([web-receiver.md](web-receiver.md)), which needs WebCodecs and HTTPS;

## Receiver side

The sender works with an unmodified receiver. A patch with client-side changes that make it better — device state in
`welcome`/`stats`, the wider overlay, the heat badge, the session lifecycle fix that makes a codec switch instant,
letterboxing and the display-mode hint — is in [`receiver/`](../receiver/README.md). It was made against an earlier
luch-android, which has since taken several of these on its own.
