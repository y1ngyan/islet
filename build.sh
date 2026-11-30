#!/bin/bash
# Islet build: single-file AppKit app, no Xcode / SwiftPM required.
set -euo pipefail
cd "$(dirname "$0")"

echo "==> compiling"
swiftc -O -swift-version 5 -target arm64-apple-macosx14.0 -o Islet main.swift

echo "==> bundling"
rm -rf Islet.app
mkdir -p Islet.app/Contents/MacOS
cp Islet Islet.app/Contents/MacOS/Islet
cp Info.plist Islet.app/Contents/Info.plist

echo "==> signing (ad-hoc)"
codesign --force --sign - Islet.app >/dev/null

echo "OK  $(pwd)/Islet.app"
