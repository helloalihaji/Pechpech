#!/bin/zsh
set -euo pipefail

SCRIPT_DIR="${0:A:h}"
TINYASR_DIR="$SCRIPT_DIR/build/tinyasr"
"$SCRIPT_DIR/scripts/build-tinyasr.sh"

TMP_BIN="$(mktemp -t persianflow-tests)"
trap 'rm -f "$TMP_BIN"' EXIT

ARCH="$(uname -m)"
SOURCES=("$SCRIPT_DIR"/Sources/*.swift)
SOURCES=(${SOURCES:#*/Main.swift})

swiftc \
    -swift-version 6 \
    -warnings-as-errors \
    -parse-as-library \
    -target "${ARCH}-apple-macos14.0" \
    -import-objc-header "$SCRIPT_DIR/Sources/TinyASRBridge.h" \
    -I "$TINYASR_DIR/include" \
    -framework AppKit \
    -framework SwiftUI \
    -framework AVFoundation \
    -framework ApplicationServices \
    -framework Carbon \
    -framework CoreGraphics \
    -framework IOKit \
    -framework QuartzCore \
    -framework UniformTypeIdentifiers \
    "${SOURCES[@]}" \
    "$SCRIPT_DIR/Tests/VerifyPersianFlow.swift" \
    "$TINYASR_DIR/libtinyasr.a" \
    -o "$TMP_BIN"

"$TMP_BIN"
