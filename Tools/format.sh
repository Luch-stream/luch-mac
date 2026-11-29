#!/usr/bin/env bash
# Format the receiver's Swift sources and check that nothing is left to reformat (.swift-format). The sender's
# modules, which came from luch-linux, keep their own hand-kept style and are not touched.
# Needs swift-format: `swift format` in recent toolchains, or `brew install swift-format`.
set -euo pipefail
cd "$(dirname "$0")/.."
DIRS=(Sources/LuchReceive Sources/LuchAudio Sources/LuchReceiveUI Sources/LuchViewer)
if command -v swift-format >/dev/null; then fmt=(swift-format); else fmt=(swift format); fi
"${fmt[@]}" format -i -r "${DIRS[@]}"
"${fmt[@]}" lint --strict -r "${DIRS[@]}"
