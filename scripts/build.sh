#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
swift build -c release --product WindowViewer
BIN_DIR="$(swift build -c release --show-bin-path)"
APP="$PWD/dist/WindowViewer.app"
mkdir -p "$APP/Contents/MacOS"
cp "$BIN_DIR/WindowViewer" "$APP/Contents/MacOS/WindowViewer"
cp Info.plist "$APP/Contents/Info.plist"
codesign --force --sign - "$APP"
codesign --verify --strict "$APP"
printf 'Built: %s\n' "$APP"
