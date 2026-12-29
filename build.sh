#!/bin/zsh
set -euo pipefail
ROOT="$(cd "$(dirname "$0")" && pwd)"
APP="/Applications/浮图.app"
STAGE_DIR="$(mktemp -d)"
trap 'rm -rf "$STAGE_DIR"' EXIT
STAGE="$STAGE_DIR/浮图.app"
BIN="$STAGE/Contents/MacOS/浮图"

mkdir -p "$STAGE/Contents/MacOS" "$STAGE/Contents/Resources"
ARCH="$(uname -m)"
swiftc -swift-version 5 -O -parse-as-library -target "${ARCH}-apple-macosx13.0" \
  -o "$BIN" \
  "$ROOT/Sources/"*.swift \
  -framework AppKit -framework ApplicationServices -framework Vision -framework Carbon -framework QuartzCore -framework CryptoKit -framework ScreenCaptureKit -framework AVFoundation -framework CoreMedia -framework CoreVideo -framework Security -framework NaturalLanguage

cp "$ROOT/Info.plist" "$STAGE/Contents/Info.plist"
cp "$ROOT/Resources/AppIcon.icns" "$STAGE/Contents/Resources/AppIcon.icns"
SIGN_IDENTITY="Juxta Local Signing"
SIGN_KEYCHAIN="$HOME/Library/Keychains/juxta-signing.keychain-db"
if [[ -f "$SIGN_KEYCHAIN" ]] && security unlock-keychain -p "" "$SIGN_KEYCHAIN" >/dev/null 2>&1 \
   && security find-identity -v -p codesigning "$SIGN_KEYCHAIN" 2>/dev/null | grep -q "\"$SIGN_IDENTITY\""; then
  codesign --force --sign "$SIGN_IDENTITY" --keychain "$SIGN_KEYCHAIN" "$STAGE"
else
  codesign --force --sign - "$STAGE"
  echo "提示：没找到签名证书「$SIGN_IDENTITY」，这次用临时签名。临时签名每次重新构建都会变，系统可能不认原来的录屏权限；运行一次 ./setup-signing.sh 可以生成固定证书。"
fi
"$BIN" --self-test

pkill -x "浮图" >/dev/null 2>&1 || true
sleep 0.2
rm -rf "$APP" "$ROOT/浮图.app"
ditto "$STAGE" "$APP"
echo "已构建：$APP"

if [[ "${1:-}" != "--no-open" ]]; then
  open "$APP"
fi
