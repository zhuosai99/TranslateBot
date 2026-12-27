#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

BUILD_CONFIG="release"

usage() {
  cat <<'USAGE'
Usage: ./scripts/build-app.sh [--debug | --release]

Build TranslateBotApp and update dist/TranslateBot.app in place.

Options:
  --debug     Fast incremental debug build (.build/debug)
  --release   Optimized release build (.build/release, default)
  -h, --help  Show this help message
USAGE
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --debug)
      BUILD_CONFIG="debug"
      shift
      ;;
    --release)
      BUILD_CONFIG="release"
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "ERROR: Unknown option: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
done

echo "==> Building TranslateBotApp ($BUILD_CONFIG)..."
SWIFT_BUILD_CMD=(swift build -c "$BUILD_CONFIG")
if [[ ! -w "$HOME/Library" ]]; then
  CACHE_ROOT="/tmp/translatebot-swift-build"
  mkdir -p "$CACHE_ROOT/clang" "$CACHE_ROOT/swift" "$CACHE_ROOT/swiftpm"
  export CLANG_MODULE_CACHE_PATH="$CACHE_ROOT/clang"
  export SWIFT_MODULECACHE_PATH="$CACHE_ROOT/swift"
  export TMPDIR="$CACHE_ROOT"
  SWIFT_BUILD_CMD=(
    swift build -c "$BUILD_CONFIG"
    --disable-sandbox
    --cache-path "$CACHE_ROOT/swiftpm"
    --config-path "$CACHE_ROOT/swiftpm"
    --security-path "$CACHE_ROOT/swiftpm"
  )
fi

"${SWIFT_BUILD_CMD[@]}"

APP_DIR="$ROOT_DIR/dist/TranslateBot.app"
CONTENTS_DIR="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"

# Update dist/TranslateBot.app in place (do NOT rm -rf $APP_DIR)
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"

BIN_SRC="$ROOT_DIR/.build/$BUILD_CONFIG/TranslateBotApp"
UI_BUNDLE_SRC="$ROOT_DIR/.build/$BUILD_CONFIG/TranslateBot_TranslateBotUI.bundle"

if [[ ! -f "$BIN_SRC" ]]; then
  echo "ERROR: Built binary not found at $BIN_SRC" >&2
  exit 1
fi

if [[ ! -d "$UI_BUNDLE_SRC" ]]; then
  echo "ERROR: UI resource bundle not found at $UI_BUNDLE_SRC" >&2
  exit 1
fi

cp "$BIN_SRC" "$MACOS_DIR/TranslateBotApp.tmp"
chmod +x "$MACOS_DIR/TranslateBotApp.tmp"
mv -f "$MACOS_DIR/TranslateBotApp.tmp" "$MACOS_DIR/TranslateBotApp"

rm -rf "$RESOURCES_DIR/TranslateBot_TranslateBotUI.bundle"
cp -R "$UI_BUNDLE_SRC" "$RESOURCES_DIR/"

cat > "$CONTENTS_DIR/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleExecutable</key>
    <string>TranslateBotApp</string>
    <key>CFBundleIdentifier</key>
    <string>com.translatebot.app</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>TranslateBot</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>13.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSAccessibilityUsageDescription</key>
    <string>TranslateBot 需要辅助功能权限以读取划词选中的英文文本并避免误触发。</string>
</dict>
</plist>
PLIST

# Auto-select signing identity in priority order:
# 1. $TRANSLATEBOT_SIGN_IDENTITY
# 2. "TranslateBot Local Dev"
# 3. First valid "Apple Development:" identity
# 4. Ad-hoc "-"
SIGN_IDENTITY=""
SIGN_MODE="stable"
IDENTITIES_OUTPUT="$(security find-identity -v -p codesigning 2>/dev/null || true)"

if [[ -n "${TRANSLATEBOT_SIGN_IDENTITY:-}" ]]; then
  SIGN_IDENTITY="$TRANSLATEBOT_SIGN_IDENTITY"
  if [[ "$SIGN_IDENTITY" == "-" ]]; then
    SIGN_MODE="adhoc"
  fi
elif grep -Fq "TranslateBot Local Dev" <<<"$IDENTITIES_OUTPUT"; then
  SIGN_IDENTITY="TranslateBot Local Dev"
else
  APPLE_DEV_ID="$(sed -n 's/.*"\(Apple Development:[^"]*\)".*/\1/p' <<<"$IDENTITIES_OUTPUT" | head -n 1 || true)"
  if [[ -n "$APPLE_DEV_ID" ]]; then
    SIGN_IDENTITY="$APPLE_DEV_ID"
  else
    SIGN_IDENTITY="-"
    SIGN_MODE="adhoc"
  fi
fi

if [[ "$SIGN_MODE" == "stable" ]]; then
  echo "==> Signing $APP_DIR with stable certificate: \"$SIGN_IDENTITY\"..."
else
  echo "==> Signing $APP_DIR with ad-hoc signature (-)..."
fi

if ! codesign --force --deep --sign "$SIGN_IDENTITY" "$APP_DIR"; then
  echo "WARNING: codesign failed (continuing with unsigned bundle)." >&2
fi

if [[ "$SIGN_MODE" == "adhoc" ]]; then
  echo "Tip: 运行一次 ./scripts/setup-signing.sh 建立本地固定签名证书后，后续重新构建将不再重置辅助功能权限。"
fi

echo "==> Built $APP_DIR ($BUILD_CONFIG, signing=$SIGN_MODE) successfully."
