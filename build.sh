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
SIGN_IDENTITY="Juxta Local Signing"
SIGN_KEYCHAIN="$HOME/Library/Keychains/juxta-signing.keychain-db"
if [[ -f "$SIGN_KEYCHAIN" ]] && security unlock-keychain -p "" "$SIGN_KEYCHAIN" >/dev/null 2>&1 \
   && security find-identity -v -p codesigning "$SIGN_KEYCHAIN" 2>/dev/null | grep -q "\"$SIGN_IDENTITY\""; then
  codesign --force --sign "$SIGN_IDENTITY" --keychain "$SIGN_KEYCHAIN" "$APP"
else
  codesign --force --sign - "$APP"
  echo "提示：没找到签名证书「$SIGN_IDENTITY」，这次用临时签名。临时签名每次重新构建都会变，系统可能不认原来的录屏权限；运行一次 ./setup-signing.sh 可以生成固定证书。"
fi
"$BIN" --self-test
echo "已构建：$APP"

if [[ "${1:-}" != "--no-open" ]]; then
  open "$APP"
fi
