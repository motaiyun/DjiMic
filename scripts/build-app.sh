#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="DjiMic"
APP_BUNDLE="$ROOT_DIR/build/${APP_NAME}.app"
CONTENTS="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS/MacOS"
RES_DIR="$CONTENTS/Resources"

cd "$ROOT_DIR"
echo "==> Running unit tests..."
swift test

echo "==> Building Release binary..."
swift build -c release

BIN_PATH="$(swift build -c release --show-bin-path)/${APP_NAME}"
if [[ ! -f "$BIN_PATH" ]]; then
  echo "ERROR: Release binary not found at $BIN_PATH" >&2
  exit 1
fi

ICON_SRC="$ROOT_DIR/Resources/AppIcon.icns"
if [[ ! -f "$ICON_SRC" ]]; then
  echo "ERROR: App icon not found at $ICON_SRC (run scripts/generate-icon.py first)" >&2
  exit 1
fi

echo "==> Assembling $APP_BUNDLE..."
rm -rf "$APP_BUNDLE"
mkdir -p "$MACOS_DIR" "$RES_DIR"
cp "$BIN_PATH" "$MACOS_DIR/$APP_NAME"
chmod +x "$MACOS_DIR/$APP_NAME"
cp "$ICON_SRC" "$RES_DIR/AppIcon.icns"

cat > "$CONTENTS/Info.plist" << 'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleExecutable</key>
    <string>DjiMic</string>
    <key>CFBundleIdentifier</key>
    <string>com.laomo.djimic</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>DjiMic</string>
    <key>CFBundleDisplayName</key>
    <string>DjiMic</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0.0</string>
    <key>CFBundleVersion</key>
    <string>14</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSBluetoothAlwaysUsageDescription</key>
    <string>DjiMic 需要蓝牙权限连接 DJI Mic 2 / Mic Mini 的标准 SPP 通道，用于接收 48kHz 高清语音与物理按键状态。</string>
    <key>NSBluetoothPeripheralUsageDescription</key>
    <string>DjiMic 需要蓝牙权限连接 DJI Mic 发射器。</string>
</dict>
</plist>
EOF

# Resolve persistent code signing identity (preserves macOS TCC Accessibility & Bluetooth across rebuilds).
SIGN_IDENTITY="${DJIMIC_SIGN_IDENTITY:-}"
if [[ -z "$SIGN_IDENTITY" ]]; then
  IDENTITIES="$(security find-identity -v -p codesigning 2>/dev/null || true)"
  if echo "$IDENTITIES" | grep -q 'Apple Development:'; then
    SIGN_IDENTITY="$(echo "$IDENTITIES" | sed -n 's/.*"\(Apple Development:[^"]*\)".*/\1/p' | head -n 1)"
  elif echo "$IDENTITIES" | grep -q '"LocalDev"'; then
    SIGN_IDENTITY="LocalDev"
  else
    SIGN_IDENTITY="-"
  fi
fi

echo "==> Signing $APP_BUNDLE (identity=$SIGN_IDENTITY)..."
if [[ "$SIGN_IDENTITY" == "-" ]]; then
  codesign --force --deep --identifier com.laomo.djimic --sign - "$APP_BUNDLE"
else
  codesign --force --deep --identifier com.laomo.djimic --sign "$SIGN_IDENTITY" --timestamp=none "$APP_BUNDLE"
fi

echo "==> Verifying signature..."
codesign --verify --deep --strict "$APP_BUNDLE"

echo "==> Built successfully: $APP_BUNDLE"
