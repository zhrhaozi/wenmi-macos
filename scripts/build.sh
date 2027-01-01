#!/bin/bash
set -euo pipefail
SOURCE_DIR="$(cd "$(dirname "$0")/.." && pwd)"
OUTPUT_DIR="${WENMI_OUTPUT_DIR:-$(dirname "$SOURCE_DIR")}"
BUILD_DIR="${WENMI_BUILD_DIR:-$SOURCE_DIR/.build-release}"
ISOLATED_TEST_BUILD="${WENMI_ISOLATED_TEST_BUILD:-1}"
SWIFT_FLAGS=()
PLIST_ISOLATED_LINE=""
if [ "$ISOLATED_TEST_BUILD" = "1" ]; then
    SWIFT_FLAGS=(-Xswiftc -DWENMI_ISOLATED_TEST_BUILD)
    PLIST_ISOLATED_LINE="<key>WenmiIsolatedTestBuild</key><true/>"
fi
export PATH="/opt/homebrew/bin:$HOME/.cargo/bin:$PATH"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
mkdir -p "$OUTPUT_DIR" "$BUILD_DIR"
swift build --package-path "$SOURCE_DIR" --scratch-path "$BUILD_DIR" -c release ${SWIFT_FLAGS[@]+"${SWIFT_FLAGS[@]}"}
SWIFT_BIN="$(swift build --package-path "$SOURCE_DIR" --scratch-path "$BUILD_DIR" -c release ${SWIFT_FLAGS[@]+"${SWIFT_FLAGS[@]}"} --show-bin-path)"
cargo build --release --locked --manifest-path "$SOURCE_DIR/SheetParser/Cargo.toml"
RUST_BIN="${CARGO_TARGET_DIR:-$SOURCE_DIR/SheetParser/target}/release/wenmi-sheets"
APP="$OUTPUT_DIR/文觅.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$SWIFT_BIN/Wenmi" "$SWIFT_BIN/WenmiWorker" "$SWIFT_BIN/wenmi-cli" "$APP/Contents/MacOS/"
cp "$RUST_BIN" "$APP/Contents/MacOS/WenmiSheets"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>com.local.wenmi</string>
<key>CFBundleName</key><string>文觅</string>
<key>CFBundleDisplayName</key><string>文觅</string>
<key>CFBundleExecutable</key><string>Wenmi</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>1.3.0</string>
<key>CFBundleVersion</key><string>11</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>NSHighResolutionCapable</key><true/>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>NSHumanReadableCopyright</key><string>文觅 · 本地文档检索</string>
${PLIST_ISOLATED_LINE}
</dict></plist>
PLIST
swift "$SOURCE_DIR/scripts/draw_icon.swift" "$BUILD_DIR/AppIcon.iconset"
iconutil -c icns "$BUILD_DIR/AppIcon.iconset" -o "$APP/Contents/Resources/AppIcon.icns"
cp "$SOURCE_DIR/THIRD_PARTY_NOTICES.txt" "$APP/Contents/Resources/"
cp "$SOURCE_DIR/THIRD_PARTY_LICENSES.txt" "$APP/Contents/Resources/"
if [ -d "$SOURCE_DIR/Resources/SemanticModel" ]; then
    rm -rf "$APP/Contents/Resources/SemanticModel"
    cp -R "$SOURCE_DIR/Resources/SemanticModel" "$APP/Contents/Resources/SemanticModel"
fi
for BIN in "$APP/Contents/MacOS/"*; do codesign --force --sign - "$BIN"; done
codesign --force --sign - "$APP"
codesign --verify --deep --strict "$APP"
printf 'Built: %s\n' "$APP"
