#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_DIR="$ROOT_DIR/app"
BUILD_DIR="$ROOT_DIR/build"
APP_BUNDLE="$BUILD_DIR/MacBookDSU.app"
ICONSET_DIR="$BUILD_DIR/AppIcon.iconset"

rm -rf "$APP_BUNDLE" "$ICONSET_DIR"
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources"

echo "[1/4] Compiling MacBookDSU..."
swiftc \
    -swift-version 5 \
    -O \
    -target arm64-apple-macosx14.0 \
    -framework Cocoa \
    -framework IOKit \
    -o "$APP_BUNDLE/Contents/MacOS/MacBookDSU" \
    "$APP_DIR"/Sources/*.swift

echo "[2/4] Generating AppIcon.icns..."
swift "$APP_DIR/generate_icon.swift" "$ICONSET_DIR"
iconutil -c icns "$ICONSET_DIR" -o "$APP_BUNDLE/Contents/Resources/AppIcon.icns"
rm -rf "$ICONSET_DIR"

echo "[3/4] Copying Info.plist..."
cp "$APP_DIR/Info.plist" "$APP_BUNDLE/Contents/Info.plist"

echo "[4/4] Ad-hoc signing MacBookDSU.app (no sandbox)..."
codesign --force --deep --sign - "$APP_BUNDLE"
codesign --verify --deep --strict "$APP_BUNDLE"

echo "Built: $APP_BUNDLE"
