#!/bin/bash
# 使い方:
#   ./build.sh            build/Hayami.app を作る
#   ./build.sh --install  作ったあと「アプリケーション」に入れて開く
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
cd "$(dirname "$0")"

if [ "$(uname)" != "Darwin" ]; then echo "Macで実行してください。"; exit 1; fi
if ! xcode-select -p >/dev/null 2>&1; then
  echo "Appleの開発ツールが必要です。インストールが終わったら、もう一度実行してください。"
  xcode-select --install || true
  exit 1
fi

APP="build/Hayami.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

echo "アプリを組み立てています..."
xcrun swiftc -O -swift-version 5 -parse-as-library \
  -target "$(uname -m)-apple-macos12.0" \
  -o "$APP/Contents/MacOS/Hayami" Sources/App.swift
codesign --force --sign - "$APP"
echo "完了しました: $APP"

if [ "${1:-}" = "--install" ]; then
  DEST="/Applications"
  if [ ! -w "$DEST" ]; then DEST="$HOME/Applications"; mkdir -p "$DEST"; fi
  pkill -x Hayami 2>/dev/null || true
  rm -rf "$DEST/Hayami.app"
  ditto "$APP" "$DEST/Hayami.app"
  /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$DEST/Hayami.app" || true
  echo "インストールしました: $DEST/Hayami.app"
  open "$DEST/Hayami.app"
fi
