# Notes for contributors and coding agents

Luch for macOS and iOS, in Swift: `Luch.app` (the menu bar sender and receiver), `luchctl`, `LuchViewer.app`, and the
iOS app in `ios/`. The wire protocol is [PROTOCOL.md](https://github.com/Luch-stream/luch-android/blob/main/PROTOCOL.md)
in luch-android, with its JSON Schemas: a change to the protocol goes there first, then to luch-linux, then here and
to luch-win. User documentation: https://luch-stream.github.io/ (and `/llms.txt` there).

## Layout

- `Sources/`: one Swift module per layer (`LuchProto`, `LuchNet`, `LuchMedia`, `LuchEngine`, `LuchTV`,
  `LuchReceive`, `LuchApp`...). Which module may import which is the contract in `Bylaws.swift`, checked by
  `bylaws lint` in CI (`.github/workflows/rules.yml`).
- `Tests/`: XCTest, with fake TVs and fake receivers. `Tools/`: the app's build scripts, the release, generators.
- `docs/`: [building.md](docs/building.md) (every part and what it uses), and one page per feature
  ([finding.md](docs/finding.md), [pairing.md](docs/pairing.md), [receiving.md](docs/receiving.md),
  [other-tvs.md](docs/other-tvs.md)...). Read the one for the part you change.

## Build and test

- Requirements and steps: [docs/building.md](docs/building.md). What CI runs (`.github/workflows/macos.yml`):
  `swift build -c release`, `swift test`, `./Tools/make-app.sh`, the iOS packages built for the simulator.
- Tests first: a failing test that shows the bug or the feature, then the code. Every feature also gets a
  [parity scenario](https://luch-stream.github.io/integrate/parity/).

## Things that are easy to get wrong

- A test against a fake is not a test on the device: say which one you ran.
- A rebuilt, re-signed app can be a new program to macOS: the local network permission may be asked again, and until it is given connections fail.
- Never put real host names, IP addresses or user names in docs, tests or logs you post: use `Living room TV`,
  `192.168.1.x`.
- Crash reports are sent automatically: never log a pairing key, a token or a password.

## Parked work that needs hardware

Some Luch work is parked until someone with the device does it and verifies it live: game consoles as a source on a
receiver (Xbox, PlayStation, Switch), and features built but never checked on real TVs, GPUs and phones. See
https://luch-stream.github.io/integrate/needs-hardware/. Don't start it unless the person you work for has the
device; never claim it works without the live checks listed there.
