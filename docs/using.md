# Using Luch: the menu, luchctl and luch

[Luch for macOS](../README.md) · [All docs](README.md) · [Docs portal](https://luch-stream.github.io/)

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
