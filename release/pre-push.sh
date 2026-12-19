#!/bin/bash
# The privacy gate before anything is pushed from this checkout (the repository is public). It scans exactly what a push
# publishes — the pushed tree, every older file version the pushed commits carry, every path name they use, and the new
# commit messages — with slackme-privacy-scan --public (swift/Sources/slackme-privacy-scan, built here from this
# checkout, in swift/.build/privacy-scan), fed with an install's data (config, .env, state, knowledge) and the
# organisation denylist kept with it. Commit authors and committers must be GitHub no-reply identities.
#
#   data:     SLACKME_DATA_ROOT, else the app's (~/Library/Application Support/SlackMe)
#   denylist: SLACKME_ORG_DENYLIST, else <data>/private/org-denylist.txt (a term per line; re: or rei: for a regex)
#   not private: org-allowlist.txt beside the denylist (optional; names the install picks up that are public, such as
#             a Slack app's own name; one whole name per line)
#
# As the pre-push hook (a missing gate blocks the push):
#   printf '#!/bin/sh\nexec "$(git rev-parse --show-toplevel)/release/pre-push.sh" "$@"\n' > .git/hooks/pre-push
#   chmod +x .git/hooks/pre-push
# By hand, in the checkout:
#   echo "refs/heads/main $(git rev-parse HEAD) refs/heads/main $(git rev-parse origin/main)" | release/pre-push.sh
#
# Fails closed: a missing piece (the install's config or .env, the denylist, a scan that does not build) blocks the push.
set -euo pipefail
REPO="$(git rev-parse --show-toplevel)"
DATA="${SLACKME_DATA_ROOT:-$HOME/Library/Application Support/SlackMe}"
DENY="${SLACKME_ORG_DENYLIST:-$DATA/private/org-denylist.txt}"
block() { echo "pre-push: $* — push blocked" >&2; exit 1; }
[ -f "$DATA/config/slackme.json" ] || block "$DATA has no config/slackme.json"
[ -f "$DATA/.env" ] || block "$DATA has no .env"
[ -f "$DENY" ] || block "no organisation denylist at $DENY"
# Its own build folder: the tests' builds (other compiler flags) and a dev install's swift/.build/release stay as they are.
SCAN_BUILD=(swift build --package-path "$REPO/swift" --scratch-path "$REPO/swift/.build/privacy-scan" --product slackme-privacy-scan)
"${SCAN_BUILD[@]}" > /dev/null 2>&1 || block "slackme-privacy-scan does not build (${SCAN_BUILD[*]})"
SCAN="$("${SCAN_BUILD[@]}" --show-bin-path)/slackme-privacy-scan"
[ -x "$SCAN" ] || block "no slackme-privacy-scan at $SCAN"
# The repository being pushed to (git passes its URL; by hand: origin) is not private, though the install lists it.
URL="${2:-$(git -C "$REPO" remote get-url origin)}"
ZERO=0000000000000000000000000000000000000000
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
status=0
n=0
while read -r lref lsha rref rsha; do
  [ -n "${lsha:-}" ] || continue
  [ "$lsha" = "$ZERO" ] && continue # deleting a remote branch: nothing to scan
  n=$((n + 1))
  T="$TMP/$n"
  mkdir -p "$T"
  git -C "$REPO" archive "$lsha" | tar -x -C "$T"
  if [ "$rsha" = "$ZERO" ]; then range=("$lsha" --not --remotes); else range=("$rsha..$lsha"); fi
  # Every pushed commit is published, not only the last: each file version that a pushed commit has and the last one
  # does not (changed or removed on the way) goes in too, as PUSHED-HISTORY/<object id>/<its path>.
  git -C "$REPO" ls-tree -r "$lsha" | awk '{print $3}' | sort -u > "$TMP/tip-$n.txt"
  git -C "$REPO" rev-list --objects "${range[@]}" > "$TMP/objects-$n.txt"
  git -C "$REPO" cat-file --batch-check='%(objectname) %(objecttype) %(rest)' < "$TMP/objects-$n.txt" > "$TMP/typed-$n.txt"
  h=0
  while read -r oid type path; do
    [ "$type" = blob ] || continue
    grep -qx "$oid" "$TMP/tip-$n.txt" && continue
    mkdir -p "$(dirname "$T/PUSHED-HISTORY/$oid/$path")"
    git -C "$REPO" cat-file blob "$oid" > "$T/PUSHED-HISTORY/$oid/$path"
    h=$((h + 1))
  done < "$TMP/typed-$n.txt"
  # A version is listed under one path, and one the last commit also has is not copied again: the names every pushed
  # commit uses (a file once named otherwise, a deleted one) go in as a list.
  git -C "$REPO" log --format= --name-only --no-renames -m "${range[@]}" | sort -u > "$T/PUSHED-PATHS.txt"
  # The commit messages are published too, and so is who made them: each author and committer must be a GitHub
  # no-reply address (<id>+<login>@users.noreply.github.com) named as that login, never a real address or name.
  git -C "$REPO" log --format='%B' "${range[@]}" > "$T/PUSHED-COMMIT-MESSAGES.txt"
  while IFS='|' read -r an ae cn ce; do
    for pair in "$an|$ae" "$cn|$ce"; do
      name=${pair%%|*}
      addr=${pair#*|}
      login=$(printf '%s' "$addr" | sed -nE 's/^([0-9]+\+)?([A-Za-z0-9-]+)@users\.noreply\.github\.com$/\2/p')
      if [ -z "$login" ] || [ "$name" != "$login" ]; then
        echo "pre-push: a commit's author or committer is not a GitHub no-reply identity named as its login" >&2
        status=1
      fi
    done
  done < <(git -C "$REPO" log --format='%an|%ae|%cn|%ce' "${range[@]}" | sort -u)
  echo "pre-push: $lref → $rref (${lsha:0:7}): $(grep -c . "$TMP/objects-$n.txt" | tr -d ' ') new objects, $h older file versions, $(grep -c . "$T/PUSHED-PATHS.txt" | tr -d ' ') paths"
  if ! SLACKME_DATA_ROOT="$DATA" SLACKME_ORG_DENYLIST="$DENY" SLACKME_PUBLIC_REPO="$URL" "$SCAN" --public "$T"; then
    status=1
  fi
done
[ "$n" -gt 0 ] || exit 0
[ "$status" = 0 ] || block "the scan did not pass (see above)"
echo "pre-push: privacy scan passed"
