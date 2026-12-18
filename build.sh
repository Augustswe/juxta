#!/bin/zsh
set -euo pipefail
ROOT="$(cd "$(dirname "$0")" && pwd)"
APP="$ROOT/贴图工具.app"
BIN="$APP/Contents/MacOS/贴图工具"

if [[ -d "$APP" ]]; then
  pkill -f "$BIN" >/dev/null 2>&1 || true
  sleep 0.2
  rm -rf "$APP"
fi

mkdir -p "$APP/Contents/MacOS"
ARCH="$(uname -m)"
swiftc -swift-version 5 -O -parse-as-library -target "${ARCH}-apple-macosx13.0" \
  -o "$BIN" \
  "$ROOT/Sources/"*.swift \
  -framework AppKit -framework ApplicationServices -framework Vision -framework Carbon -framework QuartzCore -framework CryptoKit -framework ScreenCaptureKit -framework AVFoundation -framework CoreMedia -framework CoreVideo -framework Security

mkdir -p "$APP/Contents/Resources"
cp "$ROOT/Info.plist" "$APP/Contents/Info.plist"
cp "$ROOT/Resources/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
codesign --force --sign - "$APP"
"$BIN" --self-test
echo "已构建：$APP"

if [[ "${1:-}" != "--no-open" ]]; then
  open "$APP"
fi
