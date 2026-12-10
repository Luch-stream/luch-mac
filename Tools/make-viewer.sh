#!/bin/bash
# Builds LuchViewer.app — the Mac as a Luch receiver. It needs Local Network access (Bonjour and the
# control channel), not Screen Recording.
#
#   ./Tools/make-viewer.sh
#   SIGN_ID="<your code-signing identity>" ./Tools/make-viewer.sh
# SPDX-License-Identifier: GPL-3.0-or-later
set -euo pipefail
cd "$(dirname "$0")/.."

APP=".build/LuchViewer.app"
BIN=".build/release/LuchViewer"

if pgrep -f "LuchViewer.app/Contents/MacOS/LuchViewer" >/dev/null 2>&1; then
    echo "LuchViewer.app is running — quit it from the menu first"
    exit 1
fi

export CLANG_MODULE_CACHE_PATH="$PWD/.mc" SWIFT_MODULECACHE_PATH="$PWD/.mc"
swift build --disable-sandbox -c release --cache-path ./.spm-cache --scratch-path ./.build

mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Frameworks"
cp "$BIN" "$APP/Contents/MacOS/LuchViewer"
# libopus inside the app, as Luch.app has it: from Homebrew the viewer would not start on a Mac without it, nor load
# under the hardened runtime of a Developer ID build (another team's library).
OPUS=$(otool -L "$APP/Contents/MacOS/LuchViewer" | awk '/libopus/ {print $1}')
if [ -n "$OPUS" ]; then
    cp -L "$OPUS" "$APP/Contents/Frameworks/libopus.0.dylib"
    chmod u+w "$APP/Contents/Frameworks/libopus.0.dylib"
    install_name_tool -id @rpath/libopus.0.dylib "$APP/Contents/Frameworks/libopus.0.dylib"
    install_name_tool -change "$OPUS" @executable_path/../Frameworks/libopus.0.dylib "$APP/Contents/MacOS/LuchViewer"
fi

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key><string>LuchViewer</string>
    <key>CFBundleIdentifier</key><string>dev.luch.viewer</string>
    <key>CFBundleName</key><string>Luch Viewer</string>
    <key>CFBundleDisplayName</key><string>Luch Viewer</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>0.6.0</string>
    <key>CFBundleVersion</key><string>7</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSLocalNetworkUsageDescription</key>
    <string>Luch Viewer finds senders on the local network with Bonjour and receives the picture from them.</string>
    <key>NSBonjourServices</key>
    <array>
        <string>_luch._tcp</string>
        <string>_luchsrc._tcp</string>
    </array>
</dict>
</plist>
PLIST

# Unset: the Developer ID in the keychain, as make-app.sh; SIGN_ID=- signs ad hoc.
if [ -z "${SIGN_ID+set}" ]; then
    SIGN_ID=$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/"Developer ID Application/ {print $2; exit}' || true)
fi
[ "$SIGN_ID" = "-" ] && SIGN_ID=""
LIBS=""
[ -f "$APP/Contents/Frameworks/libopus.0.dylib" ] && LIBS="$APP/Contents/Frameworks/libopus.0.dylib"
# A Developer ID build: the hardened runtime and a timestamp, which notarization asks for (it plays sound and uses the
# network, which need no entitlement outside the sandbox).
OPTS=""
case "$SIGN_ID" in
    "Developer ID"*|[0-9A-F]*) IDS=$(security find-identity -v -p codesigning || true)
        if echo "$IDS" | grep -F "$SIGN_ID" | grep "Developer ID" >/dev/null; then OPTS="--options runtime --timestamp"; fi ;;
esac
if [ -n "$SIGN_ID" ]; then
    # shellcheck disable=SC2086
    [ -n "$LIBS" ] && codesign --force $OPTS --sign "$SIGN_ID" $LIBS
    # shellcheck disable=SC2086
    if ! codesign --force $OPTS --sign "$SIGN_ID" "$APP"; then
        echo "codesign failed with: $SIGN_ID" >&2
        exit 1
    fi
    echo "signed with: $SIGN_ID"
else
    # shellcheck disable=SC2086
    [ -n "$LIBS" ] && codesign --force --sign - $LIBS
    codesign --force --sign - "$APP"
    echo "signed ad-hoc (the Local Network grant is asked again after every rebuild; pass SIGN_ID to keep it)"
fi
echo "built $APP"
echo "run: open $APP"
