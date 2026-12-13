#!/bin/bash
# Release build of Luch for Mac, made and signed on this Mac as MTMR's build.sh does: the Developer ID in the login
# keychain, the hardened runtime, notarization with a notarytool keychain profile, the ticket stapled.
#
#   ./Tools/release.sh v0.7.0           # the tag (default: the last v* tag)
#
# Makes, in .build/dist:
#   Luch-macOS-<tag>-<arch>.zip         the stapled app, what the app's updater downloads (Sources/LuchUpdate)
#   Luch-macOS-<tag>-<arch>.zip.sha256  `<hex>  <zip>`, which the updater checks the zip against
#   Luch-macOS-<tag>-<arch>.dmg         the stapled app beside /Applications, signed, notarized and stapled itself
# then offers to upload the three to the tag's GitHub release (made if there is none).
#
# Once, on the Mac that releases (docs/signing.md):
#   - "Developer ID Application" certificate with its private key in the login keychain
#   - a notarytool keychain profile of the same team: MTMR's ("MTMR", made for MTMR's build.sh) serves, or one of
#     Luch's own: xcrun notarytool store-credentials Luch --apple-id <apple id> --team-id MUMWZ78YDU
#     (an app-specific password from account.apple.com; stored in the keychain, never in the repository)
#
# Environment:
#   SIGN_ID          the identity (default: the first "Developer ID Application" in the keychain)
#   NOTARY_PROFILE   notarytool keychain profile (default: "Luch" if it exists, else "MTMR")
#   REPORT_DSN       GlitchTip's DSN, for "Report a Problem…" and crash reports (as CI passes it; unset: make-app.sh's
#                    built-in one); a release's reports are environment production either way
#   SKIP_NOTARIZE=1  build and sign only (Gatekeeper then says "Unnotarized Developer ID")
#   UPLOAD=y|n       answer the upload question without asking; with UPLOAD=n any commit may be built and notarized
#                    (a dry run), while an upload needs the tag's commit on a clean tree
# SPDX-License-Identifier: GPL-3.0-or-later
set -euo pipefail
cd "$(dirname "$0")/.."

REPO="Luch-stream/luch-mac"
TAG="${1:-$(git describe --tags --match 'v[0-9]*' --abbrev=0)}"
case "$TAG" in v[0-9]*) ;; *) TAG="v$TAG" ;; esac
APP=".build/Luch.app"
OUT=".build/dist"

die() { echo "release: $*" >&2; exit 1; }

if [ -z "${SIGN_ID:-}" ]; then
    SIGN_ID=$(security find-identity -v -p codesigning | awk -F'"' '/"Developer ID Application/ {print $2; exit}' || true)
fi
[ -n "$SIGN_ID" ] || die 'no "Developer ID Application" identity in the keychain (security find-identity -v -p codesigning)'
case "$SIGN_ID" in "Developer ID Application"*) ;; *) die "not a Developer ID Application identity: $SIGN_ID" ;; esac
TEAM_ID=$(echo "$SIGN_ID" | sed -E 's/.*\(([A-Z0-9]{10})\)$/\1/')
if [ "${SKIP_NOTARIZE:-0}" != "1" ]; then
    # Luch's own profile, else MTMR's: the same team's credentials notarize either app.
    profile_ok() { xcrun notarytool history --keychain-profile "$1" >/dev/null 2>&1; }
    if [ -z "${NOTARY_PROFILE:-}" ]; then
        for p in Luch MTMR; do
            if profile_ok "$p"; then NOTARY_PROFILE="$p"; break; fi
        done
        [ -n "${NOTARY_PROFILE:-}" ] \
            || die "no notarytool profile \"Luch\" or \"MTMR\": xcrun notarytool store-credentials Luch --apple-id <id> --team-id $TEAM_ID"
    else
        profile_ok "$NOTARY_PROFILE" || die "notarytool profile \"$NOTARY_PROFILE\" does not answer"
    fi
    echo "Notarizing with the keychain profile: $NOTARY_PROFILE"
fi
# What is published as $TAG is $TAG: the tag's commit checked out, nothing changed. Anything else is a dry run, never
# uploaded.
if [ "$(git rev-parse "$TAG^{commit}" 2>/dev/null)" != "$(git rev-parse HEAD)" ] || [ -n "$(git status --porcelain)" ]; then
    [ "${UPLOAD:-}" = "y" ] && die "check out $TAG with a clean tree first (git checkout $TAG)"
    echo "release: HEAD is not a clean $TAG: a dry run, not uploaded"
    UPLOAD=n
fi
echo "Signing $TAG as: $SIGN_ID"

# notarytool submit, failing on anything but Accepted with Apple's log.
notarize() {
    local json
    json=$(mktemp)
    xcrun notarytool submit "$1" --keychain-profile "$NOTARY_PROFILE" --wait --output-format json > "$json" \
        || { rm -f "$json"; die "notarytool could not submit $(basename "$1")"; }
    local status id
    status=$(plutil -extract status raw -o - "$json")
    id=$(plutil -extract id raw -o - "$json")
    echo "notarization of $(basename "$1"): $status ($id)"
    if [ "$status" != "Accepted" ]; then
        xcrun notarytool log "$id" --keychain-profile "$NOTARY_PROFILE" || true
        rm -f "$json"
        die "$(basename "$1") was not accepted"
    fi
    rm -f "$json"
}

# A fresh bundle: nothing of an earlier build (an old library, a ticket) sealed into the release.
rm -rf "$APP"
SIGN_ID="$SIGN_ID" VERSION="$TAG" REPORT_ENVIRONMENT=production ./Tools/make-app.sh

codesign --verify --deep --strict --verbose=2 "$APP"
# The grants (Screen Recording, Local Network, ...) stay with an update only if the designated requirement names the
# team, not the code's hash.
DR=$(codesign -d -r- "$APP" 2>&1 | sed -n 's/^designated => //p')
echo "designated => $DR"
case "$DR" in *"anchor apple generic"*"subject.OU] = $TEAM_ID"*) ;; *) die "the designated requirement is not the team's" ;; esac
# Read whole first: grep -q leaving early would fail the pipe under pipefail.
ENT=$(codesign -d --entitlements - "$APP" 2>/dev/null || true)
case "$ENT" in *device.audio-input*) ;; *) die "$APP lacks Tools/Luch.entitlements" ;; esac
INFO=$(codesign -dv "$APP" 2>&1)
case "$INFO" in *"(runtime)"*) ;; *) die "$APP is not signed with the hardened runtime" ;; esac

# One architecture per zip: the updater looks for `-<its arch>.zip` (Sources/LuchUpdate/Release.swift).
ARCH=$(lipo -archs "$APP/Contents/MacOS/LuchApp")
case "$ARCH" in arm64|x86_64) ;; *) die "one architecture per release zip, not: $ARCH" ;; esac
NAME="Luch-macOS-$TAG-$ARCH"
rm -rf "$OUT"
mkdir -p "$OUT"

# The app first, stapled before it goes into the zip and the DMG (a zip holds no ticket of its own).
if [ "${SKIP_NOTARIZE:-0}" != "1" ]; then
    ditto -c -k --keepParent "$APP" "$OUT/notarize.zip"
    notarize "$OUT/notarize.zip"
    rm -f "$OUT/notarize.zip"
    xcrun stapler staple "$APP"
    xcrun stapler validate "$APP"
fi
spctl -a -vv -t exec "$APP" || [ "${SKIP_NOTARIZE:-0}" = "1" ]

ditto -c -k --keepParent "$APP" "$OUT/$NAME.zip"
(cd "$OUT" && shasum -a 256 "$NAME.zip" > "$NAME.zip.sha256")

STAGE="$OUT/dmg"
mkdir -p "$STAGE"
ditto "$APP" "$STAGE/Luch.app"
ln -s /Applications "$STAGE/Applications"
hdiutil create -quiet -volname "Luch ${TAG#v}" -srcfolder "$STAGE" -fs HFS+ -format UDZO -ov "$OUT/$NAME.dmg"
rm -rf "$STAGE"
codesign --force --sign "$SIGN_ID" --timestamp "$OUT/$NAME.dmg"
if [ "${SKIP_NOTARIZE:-0}" != "1" ]; then
    notarize "$OUT/$NAME.dmg"
    xcrun stapler staple "$OUT/$NAME.dmg"
    spctl -a -vv -t open --context context:primary-signature "$OUT/$NAME.dmg"
fi

echo ""
ls -l "$OUT"
cat "$OUT/$NAME.zip.sha256"
echo "DMG SHA-256: $(shasum -a 256 "$OUT/$NAME.dmg" | awk '{print $1}')"
echo ""

[ "${SKIP_NOTARIZE:-0}" = "1" ] && { echo "Not notarized: not offered for upload."; exit 0; }
ANSWER="${UPLOAD:-}"
[ -n "$ANSWER" ] || read -r -p "Upload to $REPO's release $TAG? [y/N] " ANSWER
if [ "$ANSWER" = "y" ]; then
    FILES=("$OUT/$NAME.zip" "$OUT/$NAME.zip.sha256" "$OUT/$NAME.dmg")
    if gh release view "$TAG" -R "$REPO" >/dev/null 2>&1; then
        gh release upload "$TAG" -R "$REPO" --clobber "${FILES[@]}"
    else
        # Made with its files, so that the newest release never stands without the zip the updater looks for.
        gh release create "$TAG" -R "$REPO" --verify-tag --generate-notes "${FILES[@]}"
    fi
else
    echo "Not uploaded. Files are in $OUT."
fi
