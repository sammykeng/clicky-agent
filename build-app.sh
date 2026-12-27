#!/bin/bash
# Build Clicky + sign với identity ClickyDev (self-signed, stable).
# Cần thiết: TCC (Accessibility/Screen Recording) khóa grant vào chữ ký.
# Nếu dùng adhoc (mặc định xcodebuild) thì MỖI lần build lại đều mất permission.
# ClickyDev đã import vào login keychain — không xóa cert này.
set -e
cd "$(dirname "$0")"

xcodebuild -project leanring-buddy.xcodeproj -scheme leanring-buddy \
  -configuration Debug -derivedDataPath build CODE_SIGNING_ALLOWED=NO build

APP=build/Build/Products/Debug/Clicky.app
codesign --force --deep --sign "ClickyDev" "$APP"
echo "OK: $(codesign -dv "$APP" 2>&1 | grep -m1 Authority || echo ClickyDev)"

# Sync to /Applications nếu app đang cài ở đó — không sync thì user launch
# từ Launchpad/Dock sẽ chạy bản cũ, tưởng build chưa có feature mới.
if [ -d /Applications/Clicky.app ]; then
  pkill -x Clicky 2>/dev/null || true
  rm -rf /Applications/Clicky.app
  cp -R "$APP" /Applications/Clicky.app
  echo "Synced: /Applications/Clicky.app"
  open /Applications/Clicky.app
fi

echo "App: $PWD/$APP"
