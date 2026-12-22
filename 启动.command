#!/bin/zsh
cd "$(dirname "$0")"
if [[ -x "./浮图.app/Contents/MacOS/浮图" ]]; then
  open "./浮图.app"
elif [[ -x "/Applications/浮图.app/Contents/MacOS/浮图" ]]; then
  open "/Applications/浮图.app"
else
  ./build.sh
fi
