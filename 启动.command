#!/bin/zsh
cd "$(dirname "$0")"
APP="./贴图工具.app"
if [[ ! -x "$APP/Contents/MacOS/贴图工具" ]]; then
  ./build.sh
else
  open "$APP"
fi
