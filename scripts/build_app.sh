#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO_ROOT"

CONFIGURATION="${1:-release}"
APP_NAME="Wingsuit"
EXECUTABLE_NAME="WingsuitApp"
BUNDLE_DIR="$REPO_ROOT/dist/${APP_NAME}.app"
CONTENTS_DIR="$BUNDLE_DIR/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"

echo "Building Wingsuit ($CONFIGURATION)..."
swift build -c "$CONFIGURATION"

BIN_DIR="$(swift build -c "$CONFIGURATION" --show-bin-path)"
BIN_PATH="$BIN_DIR/$EXECUTABLE_NAME"

if [[ ! -x "$BIN_PATH" ]]; then
    echo "Error: expected executable at $BIN_PATH" >&2
    exit 1
fi

rm -rf "$BUNDLE_DIR"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"

cp "$BIN_PATH" "$MACOS_DIR/$EXECUTABLE_NAME"
chmod +x "$MACOS_DIR/$EXECUTABLE_NAME"
cp "$REPO_ROOT/Info.plist" "$CONTENTS_DIR/Info.plist"
cp "$REPO_ROOT/Resources/design-tokens.json" "$RESOURCES_DIR/design-tokens.json"
cp -R "$REPO_ROOT/Resources/MenuBarIcons" "$RESOURCES_DIR/MenuBarIcons"
if [[ -d "$REPO_ROOT/modes" ]]; then
    cp -R "$REPO_ROOT/modes" "$RESOURCES_DIR/modes"
fi
if [[ -d "$REPO_ROOT/hooks" ]]; then
    cp -R "$REPO_ROOT/hooks" "$RESOURCES_DIR/hooks"
    chmod +x "$RESOURCES_DIR/hooks"/*.sh 2>/dev/null || true
fi

# Convert AppIcon.appiconset PNGs to AppIcon.icns using a temporary .iconset directory (without Contents.json)
TMP_ICONSET_PARENT="$(mktemp -d)"
TMP_ICONSET="$TMP_ICONSET_PARENT/AppIcon.iconset"
mkdir -p "$TMP_ICONSET"
cp "$REPO_ROOT"/Resources/AppIcon.appiconset/icon_*.png "$TMP_ICONSET/"
iconutil -c icns -o "$RESOURCES_DIR/AppIcon.icns" "$TMP_ICONSET"
rm -rf "$TMP_ICONSET_PARENT"

# Select signing identity: explicit CODESIGN_IDENTITY env -> Developer ID Application -> Apple Development -> ad-hoc (-)
SIGN_IDENTITY="${CODESIGN_IDENTITY:-}"
if [[ -z "$SIGN_IDENTITY" ]]; then
    SIGN_IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null \
        | awk -F'"' '/Developer ID Application:/ { print $2; exit }')"
fi
if [[ -z "$SIGN_IDENTITY" ]]; then
    SIGN_IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null \
        | awk -F'"' '/Apple Development:/ { print $2; exit }')"
fi
if [[ -z "$SIGN_IDENTITY" ]]; then
    SIGN_IDENTITY="-"
fi

echo "Signing with identity: $SIGN_IDENTITY"
if [[ "$SIGN_IDENTITY" == "-" ]]; then
    codesign --force --deep --sign - \
        --identifier "com.wingsuit.app" \
        --entitlements "$REPO_ROOT/Wingsuit.entitlements" \
        "$BUNDLE_DIR"
else
    codesign --force --deep --sign "$SIGN_IDENTITY" \
        --options runtime \
        --timestamp \
        --identifier "com.wingsuit.app" \
        --entitlements "$REPO_ROOT/Wingsuit.entitlements" \
        "$BUNDLE_DIR"
fi

codesign --verify --verbose=2 "$BUNDLE_DIR"
codesign -dr - "$BUNDLE_DIR"
echo "Successfully built and signed: $BUNDLE_DIR"
