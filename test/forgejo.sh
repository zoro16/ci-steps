#!/usr/bin/env bash
# The Forgejo paths of the actions, against test/fixtures/forgejo/stub.py: forge detection, release/github through
# the Forgejo API (create, assets, re-run), and the jq download for runner images without jq.
set -euo pipefail
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
work=$(mktemp -d)
port=$(python3 -I -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')
python3 -I "$root/test/fixtures/forgejo/stub.py" "$port" >"$work/stub.out" 2>&1 &
pid=$!
# shellcheck disable=SC2154 # rc is assigned inside the trap
trap 'rc=$?; kill $pid 2>/dev/null; wait $pid 2>/dev/null || true; rm -rf "$work"; exit $rc' EXIT
for _ in $(seq 1 50); do curl -fsS "http://127.0.0.1:$port/_state" >/dev/null 2>&1 && break; sleep 0.1; done
fails=0
pass() { echo "ok: $*"; }
fail() { echo "FAIL: $*"; fails=$((fails + 1)); }
export RUNNER_TEMP=$work/rt GITHUB_OUTPUT=$work/out GITHUB_STEP_SUMMARY=$work/summary
mkdir -p "$RUNNER_TEMP"

if [[ $(bash -c "source '$root/lib/common.sh'; forge") == github ]]; then pass "forge: github by default"; else fail "forge default"; fi
if [[ $(FORGEJO_SERVER_URL=https://codeberg.org bash -c "source '$root/lib/common.sh'; forge") == forgejo ]]; then pass "forge: forgejo"; else fail "forge forgejo"; fi

rel() { env FORGEJO_SERVER_URL="http://127.0.0.1:$port" API_URL="http://127.0.0.1:$port/api/v1" GH_REPO=org/app GH_TOKEN=forgejo-token \
  PREFIX=v TARGET=0123456789abcdef0123456789abcdef01234567 DRAFT=false PRERELEASE=auto DRY_RUN=false "$@" "$root/release/github/release.sh"; }
echo one >"$work/app-1.0.0.aab"; echo two >"$work/notes;type=text \"x\".txt"
: >"$GITHUB_OUTPUT"
if rel VERSION=1.0.0 FILES="$work/*.aab
$work/notes*" >"$work/r1.log" 2>&1 && grep -q '^url=http://127.0.0.1:.*/org/app/releases/tag/v1.0.0$' "$GITHUB_OUTPUT" \
  && [[ $(curl -fsS "http://127.0.0.1:$port/_state" | jq -c '.releases["v1.0.0"] | [.assets, .prerelease, .target_commitish[:7]]') == '[["app-1.0.0.aab","notes;type=text \"x\".txt"],false,"0123456"]' ]]; then
  pass "release/github on Forgejo: release, tag target, two assets (one with ; and \" in its name)"
else fail "release on Forgejo: $(tail -3 "$work/r1.log"); state $(curl -fsS "http://127.0.0.1:$port/_state")"; fi
if rel VERSION=1.0.0 >"$work/r2.log" 2>&1 && grep -q 'already exists' "$work/r2.log"; then pass "release/github on Forgejo: a re-run skips"; else fail "re-run: $(tail -3 "$work/r2.log")"; fi
if rel VERSION=1.1.0-rc.1 >"$work/r3.log" 2>&1 && [[ $(curl -fsS "http://127.0.0.1:$port/_state" | jq '.releases["v1.1.0-rc.1"].prerelease') == true ]]; then
  pass "release/github on Forgejo: a pre-release"; else fail "pre-release: $(tail -3 "$work/r3.log")"; fi
if rel VERSION=2.0.0 GH_TOKEN=wrong >"$work/r4.log" 2>&1; then fail "a wrong token succeeded"
elif grep -q 'HTTP 401' "$work/r4.log"; then pass "release/github on Forgejo: a wrong token fails"; else fail "wrong token: $(tail -2 "$work/r4.log")"; fi

# jq: a PATH without it gets the pinned download.
mkdir -p "$work/bin"
for t in bash curl uname mkdir chmod mv sha256sum shasum cat grep sed rm printf dirname; do p=$(command -v "$t" || true); [[ -n $p ]] && ln -sf "$p" "$work/bin/$t"; done
if got=$(env -i PATH="$work/bin" RUNNER_TEMP="$RUNNER_TEMP" GITHUB_PATH="$work/path" HOME="$work" "$work/bin/bash" -c \
  "source '$root/lib/common.sh'; jq -nr '\"jq \\(1 + 1)\"'") && [[ $got == 'jq 2' ]] && grep -q jq-1.8.2 "$work/path"; then
  pass "jq fetched where it is missing"; else fail "jq download: $got"; fi

if (( fails > 0 )); then echo "$fails Forgejo check(s) failed"; cat "$work/stub.out"; exit 1; fi
echo "all Forgejo checks passed"
