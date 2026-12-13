#!/bin/bash
# Builds Luch.app from the SwiftPM executable and signs it. Stable signing matters: Screen Recording
# permission is tied to the signature, and ad-hoc builds need a fresh grant after every rebuild.
#
#   ./Tools/make-app.sh                     # the "Developer ID Application" identity in the keychain, if there is one
#                                           # (as MTMR's build.sh finds it); ad hoc otherwise
#   SIGN_ID="<your code-signing identity>" ./Tools/make-app.sh
#   SIGN_ID=- ./Tools/make-app.sh           # ad hoc
#   REPORT_DSN="https://<key>@<host>/<project>" ./Tools/make-app.sh   # where reports go (default: the developers'
#                                           # GlitchTip, as environment dev)
#   VERSION=0.5.1 ./Tools/make-app.sh       # the version the app says and compares with the releases (default: the
#                                           # last v* tag); BUILD the build number (default: the commit count)
# SPDX-License-Identifier: GPL-3.0-or-later
set -euo pipefail
cd "$(dirname "$0")/.."

APP=".build/Luch.app"
BIN=".build/release/LuchApp"

# The copy being rebuilt must not run; one installed elsewhere may.
if pgrep -f "^$PWD/$APP/Contents/MacOS/LuchApp" >/dev/null 2>&1; then
    echo "$APP is running — quit it from the menu first"
    exit 1
fi

# The updater compares this with the newest release's tag (Sources/LuchApp/Updates.swift).
VERSION="${VERSION:-$(git describe --tags --match 'v[0-9]*' --abbrev=0 2>/dev/null || echo v0.0.0)}"
VERSION="${VERSION#v}"
BUILD="${BUILD:-$(git rev-list --count HEAD 2>/dev/null || echo 1)}"

export CLANG_MODULE_CACHE_PATH="$PWD/.mc" SWIFT_MODULECACHE_PATH="$PWD/.mc"
# The converter's FFmpeg (once; kept in .ffmpeg).
./Tools/build-ffmpeg.sh
swift build --disable-sandbox -c release --cache-path ./.spm-cache --scratch-path ./.build
# A release that converts nothing (a manifest cached from before .ffmpeg) is no release.
if ! nm "$BIN" 2>/dev/null | grep avformat_open_input >/dev/null; then
    echo "make-app: $BIN has no FFmpeg (Tools/build-ffmpeg.sh, then rm -rf .spm-cache/manifests)" >&2
    exit 1
fi

mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Frameworks"
cp "$BIN" "$APP/Contents/MacOS/LuchApp"
# The command line and the browser extension's host, at a path that stays when the app is moved into /Applications.
cp ".build/release/luchctl" "$APP/Contents/MacOS/luchctl"
# Loaded by the system perl to read what plays (Sources/LuchEngine/NowPlaying.swift).
cp ".build/release/libLuchNowPlaying.dylib" "$APP/Contents/Frameworks/"
cp assets/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
# libopus goes inside the app: linked from Homebrew, the app would not start on a Mac without `brew install opus`.
OPUS=$(otool -L "$APP/Contents/MacOS/LuchApp" | awk '/libopus/ {print $1}')
if [ -n "$OPUS" ]; then
    cp -L "$OPUS" "$APP/Contents/Frameworks/libopus.0.dylib"
    chmod u+w "$APP/Contents/Frameworks/libopus.0.dylib"
    install_name_tool -id @rpath/libopus.0.dylib "$APP/Contents/Frameworks/libopus.0.dylib"
    install_name_tool -change "$OPUS" @executable_path/../Frameworks/libopus.0.dylib "$APP/Contents/MacOS/LuchApp"
fi

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key><string>LuchApp</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundleIdentifier</key><string>dev.luch.mac</string>
    <key>CFBundleName</key><string>Luch</string>
    <key>CFBundleDisplayName</key><string>Luch</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>VERSION</string>
    <key>CFBundleVersion</key><string>BUILD</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>LSUIElement</key><true/>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSLocalNetworkUsageDescription</key>
    <string>Luch finds receivers on the local network with Bonjour and streams the screen to them, and shows other senders' screens when Receive on This Mac is on.</string>
    <key>NSBluetoothAlwaysUsageDescription</key>
    <string>Luch finds receivers nearby over Bluetooth, and learns your TV remote's power key to turn the TV on.</string>
    <key>NSAudioCaptureUsageDescription</key>
    <string>Luch plays this Mac's own sound as late as the TVs while several play in step, so that all are heard together.</string>
    <key>NSMicrophoneUsageDescription</key>
    <string>Luch listens for a TV saying its address by sound, or times the TVs' sound to play a group together, only while you ask it to.</string>
    <key>NSCameraUsageDescription</key>
    <string>Luch reads the QR code on a TV's screen, only while you ask it to find receivers that way.</string>
    <key>NSLocationUsageDescription</key>
    <string>Luch reads the name of your Wi-Fi network only when you connect directly to a TV, to come back to it after.</string>
    <key>NSAppleEventsUsageDescription</key>
    <string>Luch asks for your administrator password to put its command line on the PATH, only when you choose to.</string>
    <key>NSLocationWhenInUseUsageDescription</key>
    <string>Luch reads the name of your Wi-Fi network only when you connect directly to a TV, to come back to it after.</string>
    <!-- Every service type the app browses or publishes: macOS lets Local Network traffic through for these only
         (BonjourServicesTests compares this list with the code). -->
    <key>NSBonjourServices</key>
    <array>
        <string>_luch._tcp</string>
        <string>_luchsrc._tcp</string>
        <string>_googlecast._tcp</string>
        <string>_airplay._tcp</string>
        <string>_raop._tcp</string>
        <string>_display._tcp</string>
    </array>
    <!-- Finder's Quick Actions / Services for selected files (Sources/LuchApp/ShowFiles.swift). -->
    <key>NSServices</key>
    <array>
        <dict>
            <key>NSMenuItem</key><dict><key>default</key><string>Show on TV with Luch</string></dict>
            <key>NSMessage</key><string>showOnTV</string>
            <key>NSPortName</key><string>Luch</string>
            <key>NSRequiredContext</key><dict/>
            <key>NSSendFileTypes</key>
            <array>
                <string>public.image</string>
                <string>public.movie</string>
                <string>public.audio</string>
                <string>com.adobe.pdf</string>
                <string>public.presentation</string>
                <string>com.apple.keynote.key</string>
                <string>org.openxmlformats.presentationml.presentation</string>
                <string>com.microsoft.powerpoint.ppt</string>
                <string>org.oasis-open.opendocument.presentation</string>
                <string>org.openxmlformats.wordprocessingml.document</string>
                <string>com.microsoft.word.doc</string>
                <string>org.openxmlformats.spreadsheetml.sheet</string>
                <string>com.microsoft.excel.xls</string>
                <string>org.oasis-open.opendocument.text</string>
                <string>org.oasis-open.opendocument.spreadsheet</string>
                <string>public.rtf</string>
            </array>
        </dict>
        <dict>
            <key>NSMenuItem</key><dict><key>default</key><string>Present on TV with Luch</string></dict>
            <key>NSMessage</key><string>presentOnTV</string>
            <key>NSPortName</key><string>Luch</string>
            <key>NSRequiredContext</key><dict/>
            <key>NSSendFileTypes</key>
            <array>
                <string>com.adobe.pdf</string>
                <string>public.presentation</string>
                <string>com.apple.keynote.key</string>
                <string>org.openxmlformats.presentationml.presentation</string>
                <string>com.microsoft.powerpoint.ppt</string>
                <string>org.oasis-open.opendocument.presentation</string>
            </array>
        </dict>
    </array>
</dict>
</plist>
PLIST
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" -c "Set :CFBundleVersion $BUILD" "$APP/Contents/Info.plist"
# The report address (LuchCrash/Sentry.swift), for "Report a Problem…" and the crash reports. A build given
# REPORT_DSN (CI's secret, Tools/release.sh) sends there as environment production; one given none (a local or
# dev build) sends to the same developers' GlitchTip as environment dev, so that its reports are told apart.
# REPORT_ENVIRONMENT overrides the environment. A DSN only lets a client add events; LUCH_REPORT_DSN="" in the
# app's environment turns sending off.
FALLBACK_DSN="https://7aa3cb49763641b895d881468fe74084@glitch.toxblh.ru/1"
if [ -n "${REPORT_DSN:-}" ]; then
    DSN="$REPORT_DSN" ENVIRONMENT="${REPORT_ENVIRONMENT:-production}"
else
    DSN="$FALLBACK_DSN" ENVIRONMENT="${REPORT_ENVIRONMENT:-dev}"
fi
/usr/libexec/PlistBuddy -c "Add :LuchReportDSN string $DSN" -c "Add :LuchReportEnvironment string $ENVIRONMENT" \
    "$APP/Contents/Info.plist"

# Unset: the Developer ID in the keychain (`security find-identity -v -p codesigning`), so that every build has the
# same designated requirement (bundle id and team) and keeps its Screen Recording and Local Network grants.
if [ -z "${SIGN_ID+set}" ]; then
    SIGN_ID=$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/"Developer ID Application/ {print $2; exit}' || true)
fi
[ "$SIGN_ID" = "-" ] && SIGN_ID=""
LIBS="$APP/Contents/Frameworks/libLuchNowPlaying.dylib"
[ -f "$APP/Contents/Frameworks/libopus.0.dylib" ] && LIBS="$LIBS $APP/Contents/Frameworks/libopus.0.dylib"
# A Developer ID build is for others: the hardened runtime and a timestamp, which notarization asks for, and the
# devices the runtime then needs named (the microphone for calibration and finding by sound, the camera for QR codes).
OPTS=""
case "$SIGN_ID" in
    "Developer ID"*|[0-9A-F]*) IDS=$(security find-identity -v -p codesigning || true)
        if echo "$IDS" | grep -F "$SIGN_ID" | grep "Developer ID" >/dev/null; then OPTS="--options runtime --timestamp"; fi ;;
esac
if [ -n "$SIGN_ID" ]; then
    # shellcheck disable=SC2086
    codesign --force $OPTS --sign "$SIGN_ID" $LIBS "$APP/Contents/MacOS/luchctl"
    # The entitlements are the app's alone: luchctl and the libraries get the runtime and a timestamp only.
    ENT=""
    [ -n "$OPTS" ] && ENT="--entitlements Tools/Luch.entitlements"
    # shellcheck disable=SC2086
    if ! codesign --force $OPTS $ENT --sign "$SIGN_ID" "$APP"; then
        echo "codesign failed with: $SIGN_ID" >&2
        exit 1
    fi
    echo "signed with: $SIGN_ID"
else
    # shellcheck disable=SC2086
    codesign --force --sign - $LIBS "$APP/Contents/MacOS/luchctl"
    codesign --force --sign - "$APP"
    echo "signed ad-hoc (Screen Recording is asked again after every rebuild; pass SIGN_ID for a stable identity)"
fi
echo "built $APP ($VERSION, build $BUILD)"
echo "run: open $APP"
