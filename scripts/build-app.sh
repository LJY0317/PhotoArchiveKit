#!/bin/sh
set -eu

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
PROJECT_DIR=$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)
APP_NAME="PhotoArchiveKit"
APP_DIR="$PROJECT_DIR/.build/$APP_NAME.app"
CONTENTS_DIR="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
EXECUTABLE_NAME="photoarchive-review"

cd "$PROJECT_DIR"
CONFIGURATION="${PHOTOARCHIVE_BUILD_CONFIGURATION:-release}"
swift build -c "$CONFIGURATION" --product "$EXECUTABLE_NAME" >&2

BIN_DIR=$(swift build -c "$CONFIGURATION" --show-bin-path)
SOURCE_EXECUTABLE="$BIN_DIR/$EXECUTABLE_NAME"

rm -rf "$APP_DIR"
mkdir -p "$MACOS_DIR" "$CONTENTS_DIR/Resources"
cp "$SOURCE_EXECUTABLE" "$MACOS_DIR/$EXECUTABLE_NAME"
chmod 755 "$MACOS_DIR/$EXECUTABLE_NAME"
xcrun actool "$PROJECT_DIR/Assets/AppIcon.icon" --compile "$CONTENTS_DIR/Resources" --app-icon AppIcon \
    --platform macosx --minimum-deployment-target 27.0 --target-device mac \
    --output-partial-info-plist "$PROJECT_DIR/.build/icon-info.plist" --errors --warnings >&2

cat > "$CONTENTS_DIR/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>ko</string>
    <key>CFBundleDisplayName</key>
    <string>PhotoArchiveKit</string>
    <key>CFBundleExecutable</key>
    <string>photoarchive-review</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIconName</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>io.photoarchivekit.app</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>PhotoArchiveKit</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>0.1.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSApplicationCategoryType</key>
    <string>public.app-category.photography</string>
    <key>LSMinimumSystemVersion</key>
    <string>27.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
</dict>
</plist>
EOF

plutil -lint "$CONTENTS_DIR/Info.plist" >/dev/null
printf '%s\n' "$APP_DIR"
