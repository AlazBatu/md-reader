#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="MDReader"
BUILD_DIR="$ROOT/build"
APP_BUNDLE="$BUILD_DIR/$APP_NAME.app"
CONTENTS="$APP_BUNDLE/Contents"

rm -rf "$APP_BUNDLE"
mkdir -p "$CONTENTS/MacOS" "$CONTENTS/Resources"

echo "Compiling $APP_NAME..."
swiftc \
  -O \
  -framework Cocoa \
  -framework WebKit \
  -framework UniformTypeIdentifiers \
  "$ROOT/src/main.swift" \
  -o "$CONTENTS/MacOS/$APP_NAME"

cp "$ROOT/resources/Info.plist" "$CONTENTS/Info.plist"
cp "$ROOT/resources/reader.html" "$CONTENTS/Resources/"
cp "$ROOT/resources/marked.min.js" "$CONTENTS/Resources/"
cp "$ROOT/resources/highlight.min.js" "$CONTENTS/Resources/"
cp "$ROOT/resources/mermaid.min.js" "$CONTENTS/Resources/"
cp "$ROOT/resources/AppIcon.icns" "$CONTENTS/Resources/"

# Ad-hoc sign so macOS LaunchServices & Gatekeeper treat bundle cleanly
codesign --force --deep --sign - "$APP_BUNDLE" >/dev/null 2>&1

echo "Built: $APP_BUNDLE"
du -sh "$APP_BUNDLE"
