# Signing and notarizing Luch for Mac

## Why

A build signed ad hoc (what CI makes without a certificate) is a different app to macOS every time: its designated
requirement is the hash of its code. Local Network, Screen Recording, the camera and the microphone are granted to
that hash, so every update loses them. Worse, Local Network is then denied **without asking again**: the updated app
finds no receivers and says nothing. A Developer ID signature's designated requirement is the bundle id and the team
(`identifier "dev.luch.mac" and anchor apple generic … and certificate leaf[subject.OU] = MUMWZ78YDU`), the same for
every build, so the grants stay. Notarization lets Gatekeeper open the download at once, without right-click › Open.

## What CI does

`.github/workflows/macos.yml`, when the repository has the secrets below:

1. **Signing identity**: the `.p12` goes into a keychain of the run's own; `SIGN_ID` becomes its Developer ID
   Application identity.
2. **Luch.app** and **LuchViewer.app** (`Tools/make-app.sh`, `Tools/make-viewer.sh`): signed with it, with the hardened
   runtime and a secure timestamp. Every piece of code inside (luchctl, libopus, libLuchNowPlaying) is signed the same
   way first, so library validation lets the app load its own libopus. Luch.app's entitlements
   (`Tools/Luch.entitlements`): the microphone, the camera, location (the Wi-Fi network's name) and Apple Events (the
   administrator's password for luchctl on the PATH). Screen Recording, Local Network and Bluetooth need none outside the
   sandbox.
3. **Notarize**: `notarytool submit --wait` with the App Store Connect API key; anything but `Accepted` prints Apple's
   log and fails the run. Then `stapler staple`, `stapler validate` and `spctl` check the result.
4. **Package**: the zip and its SHA-256 are made from the stapled app.
5. **Forget the certificate**: the run's keychain is deleted, whatever happened.

Without the secrets everything is signed ad hoc, as before. On a release tag, a certificate without the notary key
fails the run: a Developer ID build that is not notarized does not open at all from a download.

The app's updater (`Sources/LuchUpdate/Verify.swift`) takes the first Developer ID release over an ad-hoc one, and from
then on only a Developer ID build of the same team (`UpdateTests`; with `LUCH_TEST_SIGN_ID` set to an identity in the
keychain, a real signature is tested too).

## What the owner does, once

### 1. The certificate as a .p12

The certificate is in this Mac's login keychain: **Developer ID Application: Anton Palgunov (MUMWZ78YDU)**, valid to
2027-12.

1. Keychain Access › login › My Certificates › select **Developer ID Application: Anton Palgunov (MUMWZ78YDU)** (expand
   it: the private key must be under it).
2. File › Export Items… › format **Personal Information Exchange (.p12)** › save as `luch-developer-id.p12`, with a
   strong password.
3. In Terminal: `base64 -i luch-developer-id.p12 | pbcopy` (the base64 is now on the clipboard).

### 2. An App Store Connect API key for notarization

1. https://appstoreconnect.apple.com › Users and Access › Integrations › **App Store Connect API** › Team Keys › **+**.
2. Name `Luch notarization`, access **Developer**. Generate.
3. Note the **Issuer ID** (above the list, a UUID) and the key's **Key ID** (10 characters).
4. **Download API Key** (`AuthKey_<KEYID>.p8`; it can be downloaded only once).
5. `base64 -i AuthKey_<KEYID>.p8 | pbcopy`.

### 3. The GitHub secrets

https://github.com/Luch-stream/luch-mac/settings/secrets/actions › New repository secret, one each:

| Secret | Value |
|---|---|
| `MACOS_CERT_P12` | the base64 of the `.p12` (step 1.3) |
| `MACOS_CERT_PASSWORD` | the `.p12`'s password |
| `NOTARY_KEY` | the base64 of the `.p8` (step 2.5) |
| `NOTARY_KEY_ID` | the Key ID |
| `NOTARY_ISSUER` | the Issuer ID |

Then delete `luch-developer-id.p12` and `AuthKey_*.p8` from disk (or keep them only in a password manager).

### 4. Check

Run the macOS workflow by hand (Actions › macOS › Run workflow, on `main`). The log of **Notarize** ends with
`The validate action worked!` and `source=Notarized Developer ID`. On a downloaded zip:

```
spctl -a -vvv -t exec Luch.app      # accepted, source=Notarized Developer ID, origin=Developer ID Application: … (MUMWZ78YDU)
codesign -d -r- Luch.app            # designated => identifier "dev.luch.mac" and anchor apple generic … = MUMWZ78YDU
```

## Locally

```
SIGN_ID="Developer ID Application: Anton Palgunov (MUMWZ78YDU)" ./Tools/make-app.sh
codesign --verify --deep --strict --verbose=2 .build/Luch.app
spctl -a -vvv -t exec .build/Luch.app   # "rejected, source=Unnotarized Developer ID" until notarized
```

To notarize by hand with the same key: `ditto -c -k --keepParent .build/Luch.app luch.zip`, then
`xcrun notarytool submit luch.zip --key AuthKey_<KEYID>.p8 --key-id <KEYID> --issuer <ISSUER> --wait`, then
`xcrun stapler staple .build/Luch.app`.

## The first signed release

People on 0.5.2 or older (ad hoc) are asked once more for Local Network, Screen Recording and the rest when the signed
release replaces theirs: it is a new app to macOS that one last time. After that, updates keep every grant. If Local
Network was already denied silently, the app says so in its menu and opens the right pane of System Settings.
