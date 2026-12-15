#!/bin/bash
# The shareable SlackMe: ONE app with the bot, its Node runtime and the Slack watcher inside — checked, then zipped.
#
#   release/build.sh            → dist/SlackMe-<yyyy.mm.dd>.zip  (VERSION=… to override)
#   INCLUDE_PACK=1   also ship a private pack (src/actions/) — internal builds only, never public
#   TEAM_PRESET=1    prefill the setup screen with this install's repos (templates/team-preset.json)
#   NODE=<path>      the Node.js to bundle (default: config/bot-launch.json, else `command -v node`); it must be an
#                    official, Developer ID-signed build (nodejs.org or nvm) — Homebrew's links Homebrew libraries
#
# Nothing of this install's data goes in. The bot is copied from an allowlist (src/ without dotfiles or tests,
# scripts/app-save.ts, vendor/, templates/, package files, the production node_modules + tsx), and
# release/privacy-scan.ts fails the build if the owner's name, Slack ids, private hosts, private terms or secret values
# show up anywhere in the app, binaries included. The live app and bot are not touched.
set -euo pipefail
cd "$(dirname "$0")/.."
REPO="$PWD"
VERSION="${VERSION:-$(date +%Y.%m.%d)}"
DIST="${DIST:-$REPO/dist}"
STAGE="$DIST/SlackMe"
APP="$STAGE/SlackMe.app"
BOT="$APP/Contents/Resources/bot"
HELPER="$APP/Contents/Helpers/SlackMeWatcher.app"
SCRATCH="$(mktemp -d)"
trap 'rm -rf "$SCRATCH"' EXIT
export SLACKME_TEST_STATE_DIR="$SCRATCH/state"   # the tsx helpers below never touch the live bot's state
mkdir -p "$SLACKME_TEST_STATE_DIR"

echo "== 1/7 typecheck + tests"
npx tsc --noEmit -p .
npm test > "$SCRATCH/test.log" 2>&1 || { tail -40 "$SCRATCH/test.log"; echo "tests failed"; exit 1; }

echo "== 2/7 app + watcher"
rm -rf "$STAGE" && mkdir -p "$STAGE"
# The shared app's own ids, never those of a developer build on the same Mac: macOS ties single-instance, login items
# and Full Disk Access to them.
BUNDLE_ID="${BUNDLE_ID:-app.slackme}"
# SLACKME_REPO_ROOT empty: a shipped app must not carry this checkout's path (it runs its own bundled code).
CLEAN_BUILD_ENV=(env -u APP_NAME -u DISPLAY_NAME -u WATCHER_NAME -u CONFIG_NAME -u LOG_NAME -u TOKEN_SYMBOL -u LEGACY_AGENTS -u PACK_SETTINGS -u WATCHER_BUNDLE_ID)
# Internal builds with the private pack also get its settings page and token unit.
PACK_ENV=()
# An optional private/release.env (never published) may set PACK_ENV (a pack's settings page, token unit) and
# TEAM_PRESET_DEFAULT for this install's internal builds.
[ -f "$REPO/private/release.env" ] && . "$REPO/private/release.env"
[ "${INCLUDE_PACK:-0}" = 1 ] || PACK_ENV=()
# ${a[@]+"${a[@]}"}: macOS /bin/bash 3.2 aborts on an empty array under set -u.
"${CLEAN_BUILD_ENV[@]}" ${PACK_ENV[@]+"${PACK_ENV[@]}"} APP_OUT="$APP" BUNDLE_ID="$BUNDLE_ID" SLACKME_REPO_ROOT= mac/viewer/build.sh > "$SCRATCH/app.log" 2>&1 || { tail -30 "$SCRATCH/app.log"; exit 1; }
"${CLEAN_BUILD_ENV[@]}" APP_OUT="$HELPER" WATCHER_BUNDLE_ID="$BUNDLE_ID.watcher" mac/build.sh > "$SCRATCH/watcher.log" 2>&1 || { tail -30 "$SCRATCH/watcher.log"; exit 1; }

echo "== 3/7 node"
NODE="${NODE:-$(python3 -I -c 'import json;print(json.load(open("config/bot-launch.json"))["node"])' 2>/dev/null || command -v node)}"
codesign --verify --strict "$NODE"
# Captured first: under pipefail, `grep -q` closing the pipe early would fail the check on a good binary.
NODE_SIG="$(codesign -dv --verbose=2 "$NODE" 2>&1)"
grep -q "^Authority=Developer ID Application: Node.js Foundation" <<<"$NODE_SIG" && grep -q "^TeamIdentifier=HX7739G8FX$" <<<"$NODE_SIG" \
  || { echo "not an official Developer ID-signed Node.js build: $NODE (install from nodejs.org or nvm, or set NODE=…)"; exit 1; }
cp "$NODE" "$APP/Contents/MacOS/node"

echo "== 4/7 bot code (allowlist)"
mkdir -p "$BOT/scripts"
# The private pack and the old socket mode stay out unless asked for (INCLUDE_PACK=1, internal builds only).
PACK_EXCLUDES=(--exclude 'legacy/')
[ "${INCLUDE_PACK:-0}" = 1 ] || PACK_EXCLUDES+=(--exclude 'actions/')
rsync -a --exclude '.*' --exclude '*.test.ts' "${PACK_EXCLUDES[@]}" src/ "$BOT/src/"
cp scripts/app-save.ts "$BOT/scripts/"
rsync -a --exclude '.*' vendor/ "$BOT/vendor/"
rsync -a --exclude '.*' templates/ "$BOT/templates/"
cp package.json package-lock.json tsconfig.json "$BOT/"
# Only on request: it bakes this install's repo addresses into the shared app.
if [ "${TEAM_PRESET:-${TEAM_PRESET_DEFAULT:-0}}" = 1 ]; then node --import tsx release/team-preset.ts > "$BOT/templates/team-preset.json"; fi
node --import tsx release/node-modules.ts "$BOT"

echo "== 4b/7 ship the code without comments (design notes and quotes stay in the repo)"
# esbuild with the repo's tsconfig: the same transform tsx applies at run time, minus comments.
find "$BOT/src" "$BOT/scripts" -type f \( -name '*.ts' -o -name '*.mjs' \) -print0 | while IFS= read -r -d '' f; do
  node_modules/.bin/esbuild "$f" --format=esm --platform=node --target=node24 --legal-comments=none \
    --tsconfig="$REPO/tsconfig.json" --log-level=warning > "$f.tmp"
  mv "$f.tmp" "$f"
done

echo "== 4c/7 the shipped code passes the public tests (a scratch copy + test/, never in the app)"
# The package's own test script (a synthetic data root, never this install's data). Private tests (pack, golden) ran in 1/7.
cp -R "$BOT" "$SCRATCH/shipped"
rsync -a --exclude 'private/' --exclude 'golden/' test/ "$SCRATCH/shipped/test/"
# Run the way the app runs the bot (node --import tsx; the shipped node_modules has no .bin links), on a synthetic copy
# of the fixture data root — never this install's data.
(
  cd "$SCRATCH/shipped"
  FIXTURE="$(mktemp -d)" && cp -R test/fixtures/data-root/. "$FIXTURE"
  env -u SLACKME_DATA_ROOT SLACKME_DATA_ROOT="$FIXTURE" SLACKME_TEST_STATE_DIR="$(mktemp -d)" \
    node --import tsx --test $(find test -name '*.test.ts' -not -path 'test/fixtures/*' | sort) > "$SCRATCH/shipped-test.log" 2>&1
) || { grep -E "^not ok|✖" "$SCRATCH/shipped-test.log" | head -20 || true; tail -15 "$SCRATCH/shipped-test.log"; echo "shipped code fails the tests"; exit 1; }
grep -E "^ℹ (tests|pass|fail)" "$SCRATCH/shipped-test.log" | tr '\n' ' '; echo
rm -rf "$SCRATCH/shipped"

echo "== 5/7 sign"
# Outer seal only: node keeps its Developer ID signature, the watcher the one its build gave it.
codesign --force -s - "$APP"
codesign --verify --deep --strict "$APP"
[ "$(plutil -extract CFBundleIdentifier raw "$APP/Contents/Info.plist")" = "$BUNDLE_ID" ] || { echo "app bundle id is not $BUNDLE_ID"; exit 1; }
[ "$(plutil -extract CFBundleIdentifier raw "$HELPER/Contents/Info.plist")" = "$BUNDLE_ID.watcher" ] || { echo "helper bundle id is not $BUNDLE_ID.watcher"; exit 1; }

echo "== 6/7 privacy (the whole folder that ships: app + guide)"
cp "release/설치 안내.txt" "$STAGE/"
node --import tsx release/privacy-scan.ts "$STAGE"

echo "== 7/7 zip"
ZIP="$DIST/SlackMe-$VERSION.zip"
rm -f "$ZIP"
(cd "$DIST" && ditto -c -k --sequesterRsrc --keepParent SlackMe "$(basename "$ZIP")")
echo "built: $ZIP ($(du -h "$ZIP" | cut -f1); app $(du -sh "$APP" | cut -f1))"
