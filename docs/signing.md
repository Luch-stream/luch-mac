# Signing and notarizing Luch for Mac

Release builds are made on the owner's Mac, the way MTMR's are (its `build.sh`): signed with the Developer ID in the
login keychain, with the hardened runtime, notarized with a `notarytool` keychain profile and stapled. CI builds and
tests every push signed ad hoc, and never uploads to a release.

## Why

A build signed ad hoc is a different app to macOS every time: its designated requirement is the hash of its code.
Local Network, Screen Recording, Accessibility, the camera and the microphone are granted to that hash, so every
update or rebuild loses them, and Local Network is then denied **without asking again**. A Developer ID signature's
designated requirement is the bundle id and the team, the same for every build, so the grants stay:

```
designated => identifier "dev.luch.mac" and anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6]
  /* exists */ and certificate leaf[field.1.2.840.113635.100.6.1.13] /* exists */ and certificate leaf[subject.OU] = MUMWZ78YDU
```

Notarization lets Gatekeeper open the download at once, without right-click › Open or `xattr`.

## What gets signed, and how

`Tools/make-app.sh` (and `Tools/make-viewer.sh`) sign with `SIGN_ID`; unset, with the first **Developer ID
Application** identity in the keychain (`security find-identity -v -p codesigning`), and ad hoc when there is none.
`SIGN_ID=-` signs ad hoc on purpose (CI does). With a Developer ID every piece of code inside (luchctl, libopus,
libLuchNowPlaying) is signed first, then the app, all with `--options runtime --timestamp`, so library validation lets
the app load its own libopus. Luch.app's entitlements (`Tools/Luch.entitlements`):

| Entitlement | For |
|---|---|
| `com.apple.security.device.audio-input` | the microphone: calibration, finding a TV by sound |
| `com.apple.security.device.camera` | the camera: a TV's QR code |
| `com.apple.security.personal-information.location` | the Wi-Fi network's name when connecting straight to a TV |
| `com.apple.security.automation.apple-events` | the administrator's password (AppleScript) to put luchctl on the PATH |

Screen Recording, Local Network, Accessibility and Bluetooth need no entitlement outside the App Sandbox: they are
asked for by TCC through the usage strings in Info.plist. `NSBonjourServices` names every Bonjour type the code
browses or publishes (`BonjourServicesTests` compares the two).

## A release

```
./Tools/release.sh v0.7.0
```

1. Finds the Developer ID identity and the notary profile: `NOTARY_PROFILE` if given, else `Luch` if it exists, else
   `MTMR` (MTMR's, the same team's), and says which one it uses.
2. Builds Luch.app with it (`make-app.sh`), then checks `codesign --verify --deep --strict`, the hardened runtime, the
   entitlements, and that the designated requirement is the team's.
3. Notarizes the app (`notarytool submit --wait`; anything but Accepted prints Apple's log and stops), staples it,
   `stapler validate`, `spctl -a -vv -t exec`.
4. In `.build/dist`: `Luch-macOS-v0.7.0-arm64.zip` and its `.sha256` (what the app's updater downloads and checks), and
   `Luch-macOS-v0.7.0-arm64.dmg` (the app beside a link to /Applications), signed, notarized and stapled itself.
5. Asks, then uploads the three to the tag's GitHub release (made with generated notes if there is none), replacing
   what is there.

Push the tag first (both remotes) and check it out on a clean tree: only then is anything uploaded. Any other commit
is a dry run, signed and notarized for real but never uploaded (`UPLOAD=n ./Tools/release.sh v0.7.0` on main checks the
whole chain). `SKIP_NOTARIZE=1` builds and signs only; `UPLOAD=y` or `UPLOAD=n` answers the question. `REPORT_DSN` is
passed through to the app, as CI does.

The updater (`Sources/LuchUpdate/Verify.swift`) takes the first Developer ID release over an ad-hoc one, and from then
on only a Developer ID build of the same team (`UpdateTests`; with `LUCH_TEST_SIGN_ID` set to an identity in the
keychain, a real signature is tested too). People on an ad-hoc release are asked once more for their grants when the
first signed release replaces it; after that, updates keep them.

## What the owner sets up once

1. The certificate **Developer ID Application: Anton Palgunov (MUMWZ78YDU)** with its private key in the login
   keychain (it is there on the owner's Mac; `security find-identity -v -p codesigning` lists it).
2. A notary profile in the keychain. MTMR's (`MTMR`, made for its `build.sh`) is the same team's and serves as it is:
   `release.sh` takes it when there is no `Luch` profile. One of Luch's own, if wanted:

   ```
   xcrun notarytool store-credentials Luch --apple-id <Apple ID e-mail> --team-id MUMWZ78YDU
   ```

   It asks for an app-specific password (account.apple.com › Sign-In and Security › App-Specific Passwords). An App
   Store Connect API key works too: `store-credentials Luch --key AuthKey_<ID>.p8 --key-id <ID> --issuer <issuer>`.
   Check: `xcrun notarytool history --keychain-profile MTMR` (or `Luch`).
3. `gh auth login` with write access to Luch-stream/luch-mac, for the upload.

Nothing is kept in the repository or in GitHub's secrets.

## Locally, without a release

```
./Tools/make-app.sh                                  # signed with the keychain's Developer ID, if there is one
codesign --verify --deep --strict --verbose=2 .build/Luch.app
codesign -d -r- .build/Luch.app                      # the team's requirement, not a cdhash
spctl -a -vv -t exec .build/Luch.app                 # "rejected, source=Unnotarized Developer ID" until notarized
```
