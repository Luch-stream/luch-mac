# iOS

[Luch for macOS](../README.md) · [All docs](README.md) · [Docs portal](https://luch-stream.github.io/)

The iOS app is not in the App Store yet: it is coming. Until then it is built from `ios/`.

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
  scoring both sides, as the Mac does, and the extension stays inside its memory cap (1280 on the shorter side; 60
  fps, or a half or a quarter as Settings or its memory say); the sound goes at 48 kHz in 5 ms frames, PCM or Opus,
  whichever the receiver lists first. The sender alone turns: held on its side, the phone's screen is turned upright
  and sent at the landscape size with a new `start`, nothing is turned on the receiver;
- a decoder bench of its own, so its welcome prefers the codec it really decodes fastest. The bench encodes its own
  frames, so it times H.264 and HEVC; AV1 (decoded in hardware on A17 Pro, M3 and later) is timed by its first
  session, as on the Mac. Settings can choose AV1 as the codec to ask for.

```sh
cd ios
./scripts/build-opus.sh                 # libopus as Frameworks/opus.xcframework (not committed)
cp Local.xcconfig.example Local.xcconfig  # your team, signing style and profile ids (not committed)
xcodegen generate
open LuchiOS.xcodeproj
```
