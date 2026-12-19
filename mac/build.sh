#!/bin/bash
# Builds the watcher app (mac/SlackMeWatcher.app by default; a shared SlackMe carries one in Contents/Helpers).
# Every build resets its Full Disk Access: the linker gives each build a new UUID, so the ad-hoc signature's cdhash
# changes even when the source and the Info.plist (version 1.0, macOS 11.0) do not (see the note below). All optional:
#   APP_OUT=<path/X.app>      where to build (relative to mac/); default <WATCHER_NAME>.app
#   WATCHER_NAME=<name>       executable and CFBundleName; default SlackMeWatcher
#   WATCHER_BUNDLE_ID=<id>    default app.slackme.watcher. Each install's watcher needs its own, so privacy grants never mix.
#   SELFTEST=1                a test build: compiled with -D SLACKME_SELFTEST, so it has --self-test and reads
#                             SLACKME_SLACK_LOG (Sources/main.swift). Without it, as for a watcher that ships, neither is
#                             compiled in. A test copy needs its own APP_OUT and WATCHER_BUNDLE_ID.
set -euo pipefail
cd "$(dirname "$0")"
WATCHER_NAME="${WATCHER_NAME:-SlackMeWatcher}"
APP="${APP_OUT:-${WATCHER_NAME}.app}"
WATCHER_BUNDLE_ID="${WATCHER_BUNDLE_ID:-app.slackme.watcher}"
PLIST="$APP/Contents/Info.plist"
# An existing bundle keeps its Info.plist, except an id that differs from WATCHER_BUNDLE_ID. A bundle built under another
# name is refused: building into it would leave a binary its Info.plist does not name (and change its identity).
if [ -f "$PLIST" ]; then
  have="$(plutil -extract CFBundleExecutable raw -o - "$PLIST" 2>/dev/null || true)"
  if [ "$have" != "$WATCHER_NAME" ]; then
    echo "$APP runs '$have', not '$WATCHER_NAME': set WATCHER_NAME (or APP_OUT) to match. Nothing built." >&2
    exit 1
  fi
  if [ "$(plutil -extract CFBundleIdentifier raw -o - "$PLIST" 2>/dev/null)" != "$WATCHER_BUNDLE_ID" ]; then
    plutil -replace CFBundleIdentifier -string "$WATCHER_BUNDLE_ID" "$PLIST"
  fi
else
  mkdir -p "$APP/Contents/MacOS"
  cat > "$PLIST" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>${WATCHER_BUNDLE_ID}</string>
  <key>CFBundleName</key><string>${WATCHER_NAME}</string>
  <key>CFBundleExecutable</key><string>${WATCHER_NAME}</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSUIElement</key><true/>
  <key>LSBackgroundOnly</key><true/>
  <key>NSHighResolutionCapable</key><true/>
  <key>LSMinimumSystemVersion</key><string>11.0</string>
</dict>
</plist>
PLIST
fi
mkdir -p "$APP/Contents/MacOS"
# -file-prefix-map: source paths in the binary come out relative, never the build machine's.
# The test machinery (#if SLACKME_SELFTEST) only with SELFTEST=1; any other value leaves it out.
TEST_FLAGS=""
if [ "${SELFTEST:-}" = 1 ]; then TEST_FLAGS="-D SLACKME_SELFTEST"; fi
swiftc Sources/main.swift -Onone $TEST_FLAGS -file-prefix-map "$PWD=." -o "$APP/Contents/MacOS/$WATCHER_NAME" -lsqlite3
chmod +x "$APP/Contents/MacOS/$WATCHER_NAME"
# Ad-hoc sign: one identity for the whole bundle, new with every build (see the note printed below).
codesign --force --deep -s - "$APP"
codesign -dv "$APP" 2>&1 | head -5
echo "built: $(cd "$(dirname "$APP")" && pwd)/$(basename "$APP")${TEST_FLAGS:+ (a test build: SELFTEST=1)}"
echo ""
echo "⚠️  ad-hoc 서명은 빌드마다 cdhash가 바뀝니다. macOS 권한(Full Disk Access / 다른 앱 데이터 접근)은 해시에 묶여 있어"
echo "   다시 빌드하면 권한이 풀립니다: 시스템 설정 → 개인정보 보호 및 보안 → 전체 디스크 접근 권한에서"
echo "   ${WATCHER_NAME}를 지웠다가 다시 추가한 뒤 감시 앱을 다시 시작하세요 (앱이 몇 초 안에 다시 띄웁니다)"
