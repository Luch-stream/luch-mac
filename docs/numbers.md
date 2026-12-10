# Numbers and notes

[Luch for macOS](../README.md) · [All docs](README.md) · [Docs portal](https://luch-stream.github.io/)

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
