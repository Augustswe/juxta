#!/bin/zsh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
cd "$ROOT"

if [[ $# -lt 1 ]]; then
  echo "用法: ./release.sh <版本号, 如 1.3.2> [更新说明]"
  exit 1
fi

VERSION="${1#v}"
NOTES="${2:-修复与体验优化}"

if [[ ! "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "版本号格式必须为 X.Y.Z（例如 1.3.2），当前为: $VERSION"
  exit 1
fi

IFS='.' read -r MAJOR MINOR PATCH <<< "$VERSION"
if (( MINOR < 10 && PATCH < 10 )); then
  BUNDLE_VER="$((MAJOR * 100 + MINOR * 10 + PATCH))"
else
  BUNDLE_VER="$((MAJOR * 10000 + MINOR * 100 + PATCH))"
fi

if ! command -v gh >/dev/null 2>&1; then
  echo "缺少 gh CLI，无法创建 GitHub Release。"
  exit 1
fi
if ! gh auth status >/dev/null 2>&1; then
  echo "gh CLI 未登录，请先执行 gh auth login。"
  exit 1
fi

DOTNET_BIN=""
if command -v dotnet >/dev/null 2>&1; then
  DOTNET_BIN="$(command -v dotnet)"
elif [[ -x "$HOME/.dotnet/dotnet" ]]; then
  DOTNET_BIN="$HOME/.dotnet/dotnet"
else
  echo "缺少 .NET SDK，无法构建 Windows 版本。"
  exit 1
fi

if gh release view "v${VERSION}" >/dev/null 2>&1; then
  echo "Release v${VERSION} 已存在，请换一个更高的版本号。"
  exit 1
fi

echo "==> 1/5 更新版本号到 ${VERSION} (build ${BUNDLE_VER})"
python3 - "$ROOT" "$VERSION" "$BUNDLE_VER" "$NOTES" <<'PY'
import json
import pathlib
import plistlib
import re
import sys

root = pathlib.Path(sys.argv[1])
version = sys.argv[2]
bundle_ver = sys.argv[3]
notes = sys.argv[4]

plist_path = root / "Info.plist"
with plist_path.open("rb") as f:
    plist = plistlib.load(f)
plist["CFBundleShortVersionString"] = version
plist["CFBundleVersion"] = bundle_ver
with plist_path.open("wb") as f:
    plistlib.dump(plist, f, sort_keys=False)

prog_path = root / "Windows" / "Program.cs"
prog_text = prog_path.read_text(encoding="utf-8")
prog_next, count = re.subn(
    r'(public const string AppVersion = ")([^"]+)(";)',
    rf'\g<1>{version}\g<3>',
    prog_text,
    count=1,
)
if count != 1:
    raise RuntimeError("Failed to update Windows AppVersion in Program.cs")
prog_path.write_text(prog_next, encoding="utf-8")

manifest = {
    "version": version,
    "notes": notes,
    "download_url": "https://github.com/Augustswe/juxta/releases/latest",
    "release_url": "https://github.com/Augustswe/juxta/releases/latest",
    "macos_url": "https://github.com/Augustswe/juxta/releases/latest/download/juxta-macOS.zip",
    "windows_url": "https://github.com/Augustswe/juxta/releases/latest/download/juxta-Windows.zip",
}
(root / "version.json").write_text(
    json.dumps(manifest, ensure_ascii=False, indent=2) + "\n",
    encoding="utf-8",
)
PY

echo "==> 2/5 构建并打包 macOS 版"
"$ROOT/build.sh" --no-open
mkdir -p "$ROOT/dist"
rm -f "$ROOT/dist/浮图-macOS.zip"
ditto -c -k --sequesterRsrc --keepParent "/Applications/浮图.app" "$ROOT/dist/浮图-macOS.zip"

echo "==> 3/5 构建并打包 Windows 版"
"$DOTNET_BIN" publish "$ROOT/Windows/Tietu.csproj" -c Release -r win-x64 --self-contained true
WIN_EXE="$ROOT/Windows/bin/Release/net8.0/win-x64/publish/浮图.exe"
if [[ ! -f "$WIN_EXE" ]]; then
  echo "找不到 Windows 编译产物: $WIN_EXE"
  exit 1
fi
rm -f "$ROOT/dist/浮图-Windows.zip"
WIN_STAGE="$(mktemp -d)"
cp "$WIN_EXE" "$WIN_STAGE/浮图.exe"
ditto -c -k "$WIN_STAGE" "$ROOT/dist/浮图-Windows.zip"
rm -rf "$WIN_STAGE"

echo "==> 4/5 提交并推送到 origin/main"
/usr/bin/git add -A
/usr/bin/git commit -m "发布 v${VERSION}：${NOTES}"
/usr/bin/git push origin main

echo "==> 5/5 创建 GitHub Release v${VERSION}"
TMP_ASSETS="$(mktemp -d)"
trap 'rm -rf "$TMP_ASSETS"' EXIT
cp "$ROOT/dist/浮图-macOS.zip" "$TMP_ASSETS/juxta-macOS.zip"
cp "$ROOT/dist/浮图-Windows.zip" "$TMP_ASSETS/juxta-Windows.zip"
gh release create "v${VERSION}" \
  "$TMP_ASSETS/juxta-macOS.zip" \
  "$TMP_ASSETS/juxta-Windows.zip" \
  --title "浮图 v${VERSION}" \
  --notes "$NOTES"

open "/Applications/浮图.app"
echo "发布完成：v${VERSION}"
