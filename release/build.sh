#!/bin/bash
# The shareable SlackMe: ONE app with the bot (slackme-bot, a native Swift program — no Node.js) and the Slack watcher
# inside — checked, then zipped.
#
#   release/build.sh            → dist/SlackMe-<yyyy.mm.dd>.zip  (VERSION=… to override)
#   TEAM_PRESET=1    prefill the setup screen with this install's repos (templates/team-preset.json)
#   DIST=<dir>       where the app, the zip and the Swift build go (default dist/)
#   BUNDLE_ID=<id>   the app's bundle id (default app.slackme; the watcher gets <id>.watcher). A test build needs its own.
#
# The app and the watcher that ship carry no test code: the selftests run from a test build of each (SELFTEST=1, its own
# bundle id, in the scratch folder), never zipped.
#
# Nothing of this install's data goes in. The app gets the three Swift binaries (slackme-bot, slackme-guard,
# slackme-save) in Contents/MacOS, without debug symbols, and an allowlist in Contents/Resources/bot (templates/,
# vendor/). slackme-privacy-scan (release tooling from the same Swift build, never shipped) fails the build if the
# owner's name, Slack ids, private hosts, private terms or secret values show up anywhere in the app, binaries included;
# it knows them from an install's data (SLACKME_DATA_ROOT, else this checkout's, else the app's on this Mac). The live app and bot are not touched: the release build
# has its own folder (never swift/.build/release, whose binaries a dev install may be running; the tests build debug in
# swift/.build).
set -euo pipefail
cd "$(dirname "$0")/.."
REPO="$PWD"
VERSION="${VERSION:-$(date +%Y.%m.%d)}"
DIST="${DIST:-$REPO/dist}"
mkdir -p "$DIST" && DIST="$(cd "$DIST" && pwd)"
STAGE="$DIST/SlackMe"
APP="$STAGE/SlackMe.app"
MACOS="$APP/Contents/MacOS"
BOT="$APP/Contents/Resources/bot"
HELPER="$APP/Contents/Helpers/SlackMeWatcher.app"
SWIFT_BUILD="$DIST/swift-build"
BINARIES=(slackme-bot slackme-guard slackme-save)
SCRATCH="$(mktemp -d)"
trap 'rm -rf "$SCRATCH"' EXIT
# An install's data (the team preset's repos, the privacy scan's names): SLACKME_DATA_ROOT, else this checkout's own,
# else the app's on this Mac.
INSTALL_DATA="${SLACKME_DATA_ROOT:-}"
APP_DATA="$HOME/Library/Application Support/SlackMe"
if [ -z "$INSTALL_DATA" ] && [ ! -f "$REPO/config/slackme.json" ] && [ -f "$APP_DATA/config/slackme.json" ]; then INSTALL_DATA="$APP_DATA"; fi
INSTALL_DATA="${INSTALL_DATA:-$REPO}"
# The bot keeps running on this Mac while a release builds: Swift compiles at low priority, 4 jobs at a time.
SWIFT=(nice -n 10 swift)
SWIFT_ARGS=(--package-path "$REPO/swift" --scratch-path "$SWIFT_BUILD" -j 4)
# Command Line Tools without Xcode: swift test finds the Testing module only with the CLT's own framework and library
# paths. Empty with Xcode.
CLT=/Library/Developer/CommandLineTools
SWIFT_TEST_ARGS=()
if [ "$(xcode-select -p 2>/dev/null || true)" = "$CLT" ] && [ -d "$CLT/Library/Developer/Frameworks/Testing.framework" ]; then
  FW="$CLT/Library/Developer/Frameworks"
  SWIFT_TEST_ARGS=(-Xswiftc -F -Xswiftc "$FW" -Xlinker -F -Xlinker "$FW" -Xlinker -rpath -Xlinker "$FW" -Xlinker -rpath -Xlinker "$CLT/Library/Developer/usr/lib")
fi

echo "== 1/8 tests"
# A debug build in swift/.build first: the guard tests run the slackme-guard it leaves in swift/.build/debug. The tests
# never see an install's data root, and a program one starts keeps its state in the scratch folder.
# ${a[@]+"${a[@]}"}: macOS /bin/bash 3.2 aborts on an empty array under set -u.
TEST_ENV=(env -u SLACKME_DATA_ROOT -u SLACKME_CODE_ROOT SLACKME_TEST_STATE_DIR="$SCRATCH/state")
{ "${SWIFT[@]}" build --package-path swift -j 4 && "${TEST_ENV[@]}" "${SWIFT[@]}" test --package-path swift -j 4 ${SWIFT_TEST_ARGS[@]+"${SWIFT_TEST_ARGS[@]}"}; } > "$SCRATCH/swift-test.log" 2>&1 \
  || { grep -E "✘|error:" "$SCRATCH/swift-test.log" | head -20 || true; tail -5 "$SCRATCH/swift-test.log"; echo "swift tests failed"; exit 1; }
grep -E "Test run with" "$SCRATCH/swift-test.log" | tail -1 || true

echo "== 2/8 the Swift bot (release build)"
# -file-prefix-map: source paths in the binaries come out relative, never the build machine's.
SWIFT_SRC="$(cd swift && pwd -P)"
# Always from scratch: an incremental release build once kept modules compiled against an older Config layout, and
# the shipped slackme-bot crashed (SIGSEGV) as soon as it read the config, while the tests (their own build) passed.
rm -rf "$SWIFT_BUILD"
"${SWIFT[@]}" build -c release "${SWIFT_ARGS[@]}" -Xswiftc -file-prefix-map -Xswiftc "$SWIFT_SRC=." > "$SCRATCH/swift-release.log" 2>&1 \
  || { tail -30 "$SCRATCH/swift-release.log"; echo "swift release build failed"; exit 1; }
BIN="$("${SWIFT[@]}" build -c release "${SWIFT_ARGS[@]}" --show-bin-path)"

echo "== 3/8 app + watcher (and a test build of each, for the selftests)"
rm -rf "$STAGE" && mkdir -p "$STAGE"
# The shared app's own ids, never those of a developer build on the same Mac: macOS ties single-instance, login items
# and Full Disk Access to them.
BUNDLE_ID="${BUNDLE_ID:-app.slackme}"
# SLACKME_REPO_ROOT empty: a shipped app must not carry this checkout's path (it runs its own bundled code).
# SELFTEST unset: what ships is built without its test code.
CLEAN_BUILD_ENV=(env -u APP_NAME -u DISPLAY_NAME -u WATCHER_NAME -u CONFIG_NAME -u LOG_NAME -u APP_VERSION -u WATCHER_BUNDLE_ID -u SELFTEST)
# An optional private/release.env (never published) may set TEAM_PRESET_DEFAULT for this install's builds.
[ -f "$REPO/private/release.env" ] && . "$REPO/private/release.env"
"${CLEAN_BUILD_ENV[@]}" APP_OUT="$APP" BUNDLE_ID="$BUNDLE_ID" APP_VERSION="$VERSION" SLACKME_REPO_ROOT= mac/viewer/build.sh > "$SCRATCH/app.log" 2>&1 || { tail -30 "$SCRATCH/app.log"; exit 1; }
"${CLEAN_BUILD_ENV[@]}" APP_OUT="$HELPER" WATCHER_BUNDLE_ID="$BUNDLE_ID.watcher" mac/build.sh > "$SCRATCH/watcher.log" 2>&1 || { tail -30 "$SCRATCH/watcher.log"; exit 1; }
# What ships carries no test code (#if SLACKME_SELFTEST): no test mode's name in the app, no self-test in the watcher.
for s in --selftest --snapshot --tools-e2e viewer-capture; do
  if grep -qaF -e "$s" "$MACOS/SlackMe"; then echo "the app carries test code ($s)"; exit 1; fi
done
for s in --self-test SLACKME_SLACK_LOG; do
  if grep -qaF -e "$s" "$HELPER/Contents/MacOS/SlackMeWatcher"; then echo "the watcher carries test code ($s)"; exit 1; fi
done
# The selftests' own copies: the same sources with SELFTEST=1 (-D SLACKME_SELFTEST) and their own bundle ids, in the
# scratch folder (not in the folder that is scanned and zipped). Step 6 runs them.
TEST_APP="$SCRATCH/selftest/SlackMe.app"
TEST_WATCHER="$SCRATCH/selftest/SlackMeWatcher.app"
"${CLEAN_BUILD_ENV[@]}" APP_OUT="$TEST_APP" BUNDLE_ID="$BUNDLE_ID.selftest" SLACKME_REPO_ROOT= SELFTEST=1 mac/viewer/build.sh > "$SCRATCH/test-app.log" 2>&1 || { tail -30 "$SCRATCH/test-app.log"; exit 1; }
"${CLEAN_BUILD_ENV[@]}" APP_OUT="$TEST_WATCHER" WATCHER_BUNDLE_ID="$BUNDLE_ID.selftest.watcher" SELFTEST=1 mac/build.sh > "$SCRATCH/test-watcher.log" 2>&1 || { tail -30 "$SCRATCH/test-watcher.log"; exit 1; }
# And they are test builds: without the flag, --selftest would start the app itself (or, with one of its id running,
# end at once having tested nothing).
grep -qaF -e --selftest "$TEST_APP/Contents/MacOS/SlackMe" || { echo "the test app has no --selftest (built without SELFTEST=1)"; exit 1; }
grep -qaF -e --self-test "$TEST_WATCHER/Contents/MacOS/SlackMeWatcher" || { echo "the test watcher has no --self-test (built without SELFTEST=1)"; exit 1; }

echo "== 4/8 the bot: Swift binaries + code root (allowlist)"
for b in "${BINARIES[@]}"; do
  cp "$BIN/$b" "$MACOS/$b"
  # No debug symbols: their debug map names every object file by its absolute build path. strip re-signs (ad hoc).
  strip -S -x "$MACOS/$b"
  for p in "$REPO" "$(pwd -P)" "$SWIFT_SRC" "$SWIFT_BUILD"; do
    if grep -qaF "$p" "$MACOS/$b"; then echo "$b still names a build path ($p)"; exit 1; fi
  done
  # Test overrides are a debug build's (Package.swift SLACKME_TEST_STATE): the release binaries carry none.
  if grep -qaF SLACKME_TEST_ "$MACOS/$b"; then echo "$b carries a test override (SLACKME_TEST_…)"; exit 1; fi
done
mkdir -p "$BOT"
rsync -a --exclude '.*' vendor/ "$BOT/vendor/"
rsync -a --exclude '.*' templates/ "$BOT/templates/"
# Only on request: it bakes this install's repo addresses into the shared app (its config's repos, as org GitHub
# addresses the setup screen prefills).
if [ "${TEAM_PRESET:-${TEAM_PRESET_DEFAULT:-0}}" = 1 ]; then
  python3 -I - "$INSTALL_DATA/config/slackme.json" > "$BOT/templates/team-preset.json" <<'PY' || { echo "TEAM_PRESET=1: no usable config in ${INSTALL_DATA/#$HOME/~}"; exit 1; }
import json, re, sys
repos = json.load(open(sys.argv[1], encoding="utf-8")).get("repos", [])
slug = re.compile(r"[A-Za-z0-9._-]+/[A-Za-z0-9._-]+")
if not all(isinstance(r, dict) and isinstance(r.get("slug"), str) and slug.fullmatch(r["slug"]) for r in repos):
    sys.exit("config repos: every entry needs a slug owner/name")
print(json.dumps({"repos": [f"https://github.com/{r['slug']}" for r in repos]}, indent=2, ensure_ascii=False))
PY
fi

echo "== 5/8 sign"
# Outer seal only: the binaries keep the ad-hoc signature strip gave them, the watcher the one its build gave it.
codesign --force -s - "$APP"
codesign --verify --deep --strict "$APP"
[ "$(plutil -extract CFBundleIdentifier raw "$APP/Contents/Info.plist")" = "$BUNDLE_ID" ] || { echo "app bundle id is not $BUNDLE_ID"; exit 1; }
[ "$(plutil -extract CFBundleIdentifier raw "$HELPER/Contents/Info.plist")" = "$BUNDLE_ID.watcher" ] || { echo "helper bundle id is not $BUNDLE_ID.watcher"; exit 1; }

echo "== 6/8 the selftests (test build), then the app as shipped: bundled code root and bot, binaries run (scratch data root and HOME)"
# Never `slackme-bot` without a command: that is `run`, the bot itself. No SLACKME_CODE_ROOT: each binary finds
# Contents/Resources/bot from its own path, as in the app.
SMOKE="$SCRATCH/smoke"
mkdir -p "$SMOKE/data" "$SMOKE/home" "$SMOKE/tmp"
smoke() { env -i PATH=/usr/bin:/bin HOME="$SMOKE/home" TMPDIR="$SMOKE/tmp/" SLACKME_DATA_ROOT="$SMOKE/data" "$@"; }
# From the test builds (step 3): the shipped app has no --selftest (given one, it would just start), nor the watcher
# --self-test.
smoke "$TEST_APP/Contents/MacOS/SlackMe" --selftest > "$SCRATCH/selftest.log" 2>&1 || { grep -E "^FAIL" "$SCRATCH/selftest.log"; tail -3 "$SCRATCH/selftest.log"; exit 1; }
[ "$(tail -1 "$SCRATCH/selftest.log")" = "selftest: all passed" ] || { tail -3 "$SCRATCH/selftest.log"; echo "the selftests did not run to the end"; exit 1; }
tail -1 "$SCRATCH/selftest.log"
smoke "$TEST_WATCHER/Contents/MacOS/SlackMeWatcher" --self-test --data-root "$SMOKE/watcher" > "$SCRATCH/watcher-selftest.log" 2>&1 \
  || { tail -3 "$SCRATCH/watcher-selftest.log"; echo "watcher self-test failed"; exit 1; }
grep -qF "[self-test] PASS" "$SCRATCH/watcher-selftest.log" || { tail -3 "$SCRATCH/watcher-selftest.log"; echo "the watcher self-test did not run"; exit 1; }
echo "watcher self-test: passed"
smoke "$MACOS/SlackMe" --paths > "$SMOKE/paths.json"
python3 -I - "$SMOKE/paths.json" "$APP" "$SMOKE/data" <<'PY' || { cat "$SMOKE/paths.json"; echo "the app does not run the bundled Swift bot"; exit 1; }
import json, os, sys
p, app, data = json.load(open(sys.argv[1])), os.path.realpath(sys.argv[2]), os.path.realpath(sys.argv[3])
want = {"mode": "bundled", "codeRoot": app + "/Contents/Resources/bot", "dataRoot": data,
        "bot": app + "/Contents/MacOS/slackme-bot", "save": app + "/Contents/MacOS/slackme-save"}
got = {k: os.path.realpath(p[k]) if k != "mode" and isinstance(p.get(k), str) else p.get(k) for k in want}
args = p.get("botArgs") or []
if got != want or args[:2] != ["run", "--data-root"] or len(args) != 3 or os.path.realpath(args[2]) != data:
    sys.exit(f"--paths: {got} {args}")
print("app: bundled code root; slackme-bot run --data-root <data root>, slackme-save, both from Contents/MacOS")
PY
# With the data-root option the app passes (slackme-bot reads it before any command).
smoke "$MACOS/slackme-bot" help --data-root "$SMOKE/data" | grep -q '^usage: slackme-bot' || { echo "slackme-bot help failed"; exit 1; }
# The setup screen's first save: a new install's data root from the bundle's templates/.
INIT='{"kind":"init","principal":{"name":"Smoke Test"},"slackUserId":"U0FAKESMOKE1"}'
REPLY="$(printf '%s' "$INIT" | smoke "$MACOS/slackme-save")"
[ "$(printf '%s' "$REPLY" | python3 -I -c 'import json,sys; print(json.load(sys.stdin).get("ok"))')" = True ] || { echo "slackme-save init failed: $REPLY"; exit 1; }
cmp -s templates/AGENTS.md "$SMOKE/data/workspace/AGENTS.md" || { echo "slackme-save init did not use the bundled templates"; exit 1; }
# The bot loads that config (doctor reads it and writes state/backends.json; no model call, no network): a binary that
# cannot read its own config crashes here instead of on the owner's Mac.
smoke "$MACOS/slackme-bot" doctor --data-root "$SMOKE/data" > "$SCRATCH/doctor.log" 2>&1 || { tail -5 "$SCRATCH/doctor.log"; echo "slackme-bot doctor failed on a fresh config"; exit 1; }
[ -f "$SMOKE/data/state/backends.json" ] || { echo "slackme-bot doctor wrote no state/backends.json"; exit 1; }
# A guard fails closed: no hook input → exit 2.
if printf '' | smoke "$MACOS/slackme-guard" send > /dev/null 2>&1; then echo "slackme-guard send did not refuse an empty hook input"; exit 1; fi
echo "binaries: slackme-bot help, slackme-save init (bundled templates), slackme-bot doctor reads it, slackme-guard refuses"
codesign --verify --deep --strict "$APP" || { echo "running the app changed the bundle"; exit 1; }

echo "== 7/8 privacy (the whole folder that ships: app + guide, the Swift binaries included)"
cp "release/설치 안내.txt" "$STAGE/"
# Checked against the install's data (INSTALL_DATA). Without any, the scan checks shapes and this Mac's user name and
# home only.
[ "$INSTALL_DATA" != "$REPO" ] && echo "   with the install's data in ${INSTALL_DATA/#$HOME/~}"
SLACKME_DATA_ROOT="$INSTALL_DATA" "$BIN/slackme-privacy-scan" "$STAGE"

echo "== 8/8 zip"
ZIP="$DIST/SlackMe-$VERSION.zip"
rm -f "$ZIP"
(cd "$DIST" && ditto -c -k --sequesterRsrc --keepParent SlackMe "$(basename "$ZIP")")
echo "built: $ZIP ($(du -h "$ZIP" | cut -f1); app $(du -sh "$APP" | cut -f1))"
