# Luch for macOS and iOS: documentation

[Luch for macOS](../README.md) · [Docs portal](https://luch-stream.github.io/)

Luch mirrors a screen to an Android TV, a projector, a phone or another computer with the latency of game streaming.
This repository holds the Apple side of it: the Mac as a **sender** (its screen and sound to a TV), the Mac as a
**receiver** (another sender's screen in a window), and an **iOS app** that does both on an iPhone or iPad. All of it
speaks the protocol of [PROTOCOL.md](https://github.com/Toxblh/luch-android/blob/main/PROTOCOL.md), so the same
receivers and senders work with it unchanged.

Українською: [OVERVIEW.uk.md](OVERVIEW.uk.md#встановлення). Русский: [OVERVIEW.ru.md](OVERVIEW.ru.md#установка).

## Using Luch

- [Install and update](install.md): the first open, what macOS asks and when, updates, `luchctl`
- [Using Luch](using.md): the menu, the settings, `luchctl` and `luch`
- [Casting](casting.md): files, links, photos and PDFs the TV plays itself; Finder's Quick Actions
- [Presenting](presenting.md): slides on the TV, the presenter view, Do Not Disturb
- [In step](in-step.md): several TVs at once, sound modes, this Mac in step, the latency lab
- [Finding receivers](finding.md): the sweep, Bluetooth, sound and QR, Wake, connecting directly, IPv6 and AWDL
- [TVs without Luch and the web receiver](web-receiver.md): Chromecast, DLNA, Miracast, AirPlay, a browser
- [Receiving on this Mac](receiving.md): the Mac as a receiver, controlling the shown computer
- [Pairing and encryption](pairing.md)
- [Report a problem](report-a-problem.md): the report zip, sending it, crash reports
- [iOS](ios.md): the iPhone and iPad app (App Store: coming)

## Under the hood

- [Codec, size and quality](codec.md): codec grading, AV1, the encoder ladder, size modes, the TV's heat
- [Numbers and notes](numbers.md): measured latency, Opus frame sizes, VideoToolbox notes
- [What works, what does not yet](status.md), and the receiver patch
- [Build, run and test](building.md): the parts, requirements, building, tests, environment variables
- [Signing and notarizing a release](signing.md)
- [Other TVs: how each way works](other-tvs.md)
- [The protocol](PROTOCOL.md), [its live parts](PROTOCOL-LIVE.md) and [field types](PROTOCOL-TYPES.md)
