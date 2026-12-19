#!/bin/bash
# Builds the SlackMe app (mac/SlackMe.app by default): the menu bar app + dashboard that runs the bot. It needs no
# special permissions, so rebuilding it is free (unlike the watcher app, whose Full Disk Access is tied to its signature).
# Everything the build is called, and where its dev pieces are, goes into Info.plist from these (all optional):
#   APP_OUT=<path/X.app>      where to build (relative to mac/viewer); default ../<APP_NAME>.app
#   APP_NAME=<name>           executable and CFBundleName; default SlackMe
#   DISPLAY_NAME=<name>       the name people see; default SlackMe
#   BUNDLE_ID=<id>            default app.slackme. The app steps aside when another app with its id runs, so a test copy
#                             needs its own.
#   SLACKME_REPO_ROOT=<dir>   the checkout a dev build runs the bot from (SlackMeRepoRoot); default this checkout. Set it
#                             empty for a shared build that carries its bot (no local path is recorded).
#   WATCHER_NAME=<name>       the watcher app, <name>.app (SlackMeWatcherName); default SlackMeWatcher
#   CONFIG_NAME, LOG_NAME     the bot's config/<name> and state/<name> (SlackMeConfigName, SlackMeLogName);
#                             default slackme.json, slackme.log
#   TOKEN_SYMBOL=<unit>       the unit approval amounts are shown in (SlackMeTokenSymbol); default none
#   LEGACY_AGENTS="<l1> <l2>" launchd labels that ran the bot before the app did (SlackMeLegacyAgents); default none
#   SELFTEST=1                a test build: compiled with -D SLACKME_SELFTEST, so it has --selftest, the test modes
#                             (--snapshot, --tools-e2e, …), the SLACKME_TEST_* overrides and the USR1/USR2/INFO hooks
#                             (App.swift lists them). Without it, as for an app that ships, none of them is compiled in.
#                             A test copy needs its own BUNDLE_ID and APP_OUT.
set -euo pipefail
cd "$(dirname "$0")"
APP_NAME="${APP_NAME:-SlackMe}"
DISPLAY_NAME="${DISPLAY_NAME:-SlackMe}"
BUNDLE_ID="${BUNDLE_ID:-app.slackme}"
APP="${APP_OUT:-../${APP_NAME}.app}"
REPO_ROOT="${SLACKME_REPO_ROOT-$(cd ../.. && pwd)}"
WATCHER_NAME="${WATCHER_NAME:-SlackMeWatcher}"
CONFIG_NAME="${CONFIG_NAME:-slackme.json}"
LOG_NAME="${LOG_NAME:-slackme.log}"
TOKEN_SYMBOL="${TOKEN_SYMBOL:-}"
LEGACY_AGENTS="${LEGACY_AGENTS:-}"
xml() { local s="${1//&/&amp;}"; s="${s//</&lt;}"; printf '%s' "${s//>/&gt;}"; }
EXTRA="  <key>SlackMeWatcherName</key><string>$(xml "$WATCHER_NAME")</string>
  <key>SlackMeConfigName</key><string>$(xml "$CONFIG_NAME")</string>
  <key>SlackMeLogName</key><string>$(xml "$LOG_NAME")</string>"
if [ -n "$REPO_ROOT" ]; then EXTRA+=$'\n'"  <key>SlackMeRepoRoot</key><string>$(xml "$REPO_ROOT")</string>"; fi
if [ -n "$TOKEN_SYMBOL" ]; then EXTRA+=$'\n'"  <key>SlackMeTokenSymbol</key><string>$(xml "$TOKEN_SYMBOL")</string>"; fi
if [ -n "$LEGACY_AGENTS" ]; then
  EXTRA+=$'\n''  <key>SlackMeLegacyAgents</key><array>'
  for l in $LEGACY_AGENTS; do EXTRA+="<string>$(xml "$l")</string>"; done
  EXTRA+='</array>'
fi
mkdir -p "$APP/Contents/MacOS"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>$(xml "$BUNDLE_ID")</string>
  <key>CFBundleName</key><string>$(xml "$APP_NAME")</string>
  <key>CFBundleDisplayName</key><string>$(xml "$DISPLAY_NAME")</string>
  <key>CFBundleExecutable</key><string>$(xml "$APP_NAME")</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>2</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSSupportsAutomaticTermination</key><false/>
  <key>NSSupportsSuddenTermination</key><false/>
  <key>NSHighResolutionCapable</key><true/>
${EXTRA}
</dict>
</plist>
PLIST
plutil -lint "$APP/Contents/Info.plist" >/dev/null
# -file-prefix-map: source paths in the binary (assertion messages) come out relative, never the build machine's.
# The test machinery (Sources: #if SLACKME_SELFTEST) only with SELFTEST=1; any other value leaves it out.
TEST_FLAGS=""
if [ "${SELFTEST:-}" = 1 ]; then TEST_FLAGS="-D SLACKME_SELFTEST"; fi
swiftc -parse-as-library -swift-version 5 -Onone -target arm64-apple-macos14 -file-prefix-map "$PWD=." $TEST_FLAGS \
  -framework SwiftUI -framework AppKit -framework WebKit -framework ServiceManagement \
  Sources/*.swift -o "$APP/Contents/MacOS/$APP_NAME"
# The Dock / Spotlight icon, drawn by the app itself (--make-icon), then packed with iconutil.
ICON="$(mktemp -d)"
"$APP/Contents/MacOS/$APP_NAME" --make-icon "$ICON/AppIcon.iconset" >/dev/null
mkdir -p "$APP/Contents/Resources"
iconutil -c icns "$ICON/AppIcon.iconset" -o "$APP/Contents/Resources/AppIcon.icns"
rm -rf "$ICON"
# Older builds put a pack's settings sections here; the app no longer reads them.
rm -f "$APP/Contents/Resources/pack-settings.json"
codesign --force --deep -s - "$APP" >/dev/null
touch "$APP"  # nudge LaunchServices to pick up the new icon
echo "built: $(cd "$(dirname "$APP")" && pwd)/$(basename "$APP")${TEST_FLAGS:+ (a test build: SELFTEST=1)}"
