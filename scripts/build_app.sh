#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

UNIVERSAL=0
for arg in "$@"; do
    case "$arg" in
        --universal)
            UNIVERSAL=1
            ;;
        *)
            echo "Usage: $0 [--universal]" >&2
            exit 1
            ;;
    esac
done

BUILD_FLAGS=(-c release)
if [[ "$UNIVERSAL" -eq 1 ]]; then
    BUILD_FLAGS+=(--arch arm64 --arch x86_64)
    echo "==> Building WeChatExplorer (release, universal arm64 + x86_64)..."
else
    echo "==> Building WeChatExplorer (release)..."
fi

swift build "${BUILD_FLAGS[@]}"

BIN_DIR="$(swift build "${BUILD_FLAGS[@]}" --show-bin-path)"
BUILD_BIN="$BIN_DIR/WeChatExplorerApp"
if [[ ! -f "$BUILD_BIN" ]]; then
    echo "Error: binary not found at $BUILD_BIN" >&2
    exit 1
fi

APP_DIR="$ROOT_DIR/build/WeChatExplorer.app"
CONTENTS_DIR="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"
FRAMEWORKS_DIR="$CONTENTS_DIR/Frameworks"

rm -rf "$APP_DIR"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR" "$FRAMEWORKS_DIR"

cp "$BUILD_BIN" "$MACOS_DIR/WeChatExplorer"
chmod +x "$MACOS_DIR/WeChatExplorer"
cp "$ROOT_DIR/Sources/WeChatExplorerApp/Resources/Info.plist" "$CONTENTS_DIR/Info.plist"

echo "==> Inspecting linked libraries..."
OTOOL_OUT="$(otool -L "$MACOS_DIR/WeChatExplorer")"
echo "$OTOOL_OUT"

if echo "$OTOOL_OUT" | grep -q "SQLCipher.framework"; then
    echo "==> Embedding SQLCipher.framework..."
    SQLCIPHER_FW="$(find "$BIN_DIR" "$ROOT_DIR/.build" -name "SQLCipher.framework" -type d 2>/dev/null | grep -i "macos" | head -n 1 || true)"
    if [[ -z "$SQLCIPHER_FW" ]]; then
        SQLCIPHER_FW="$(find "$ROOT_DIR/.build" -name "SQLCipher.framework" -type d 2>/dev/null | head -n 1 || true)"
    fi
    if [[ -n "$SQLCIPHER_FW" ]]; then
        ditto "$SQLCIPHER_FW" "$FRAMEWORKS_DIR/SQLCipher.framework"
        codesign --force --deep --sign - "$FRAMEWORKS_DIR/SQLCipher.framework"
        install_name_tool -add_rpath "@executable_path/../Frameworks" "$MACOS_DIR/WeChatExplorer" 2>/dev/null || true
    else
        echo "Warning: SQLCipher.framework referenced but not found in .build" >&2
    fi
fi

# Clean up empty Frameworks dir if nothing was embedded
if [[ -z "$(ls -A "$FRAMEWORKS_DIR")" ]]; then
    rmdir "$FRAMEWORKS_DIR"
fi

echo "==> Ad-hoc signing $APP_DIR..."
codesign --force --deep --sign - "$APP_DIR"
codesign --verify --deep --strict --verbose=2 "$APP_DIR"

echo "==> Done: $APP_DIR"
