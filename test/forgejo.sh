#!/usr/bin/env bash
# The Forgejo paths of the actions, against test/fixtures/forgejo/stub.py: forge and code scanning detection
# (lib/forge.sh), release/github through the Forgejo API (create, assets, re-run), and the jq download for runner
# images without jq.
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

# lib/forge.sh: code scanning only where the repository has it; nothing is asked when nothing would use it.
scan() {  # repo, what -> "forge code-scanning", warnings in $work/scan.log
  : >"$work/scan.out"
  env GITHUB_OUTPUT="$work/scan.out" GITHUB_API_URL="http://127.0.0.1:$port/gh" GITHUB_REPOSITORY="$1" GH_TOKEN=forgejo-token \
    WHAT="$2" RETRY_DELAY=0 "${@:3}" "$root/lib/forge.sh" >"$work/scan.log" 2>&1
  echo "$(sed -n 's/^forge=//p' "$work/scan.out") $(sed -n 's/^code-scanning=//p' "$work/scan.out")"
}
if [[ $(scan org/public 'SARIF upload') == 'github true' && $(scan org/fresh CodeQL) == 'github true' ]]; then
  pass "code scanning: on for a public repository, and before its first upload"; else fail "code scanning on: $(cat "$work/scan.log")"; fi
if [[ $(scan org/private 'SARIF upload') == 'github false' ]] && grep -q 'SARIF upload skipped.*HTTP 403: Advanced Security.*GitHub Code Security' "$work/scan.log"; then
  pass "code scanning: off, with a warning, for a private repository without Code Security"; else fail "code scanning private: $(cat "$work/scan.log")"; fi
if [[ $(scan org/public '') == 'github false' && ! -s $work/scan.log ]]; then pass "code scanning: not asked when nothing uploads"; else fail "code scanning unasked: $(cat "$work/scan.log")"; fi
if [[ $(scan org/public CodeQL FORGEJO_SERVER_URL=https://codeberg.org) == 'forgejo false' ]] && grep -q 'Forgejo has no code scanning' "$work/scan.log"; then
  pass "code scanning: off on Forgejo"; else fail "code scanning on Forgejo: $(cat "$work/scan.log")"; fi
if [[ $(scan org/flaky CodeQL) == 'github true' ]] && ! grep -q '::warning::' "$work/scan.log"; then
  pass "code scanning: a passing error is asked again"; else fail "code scanning flaky: $(cat "$work/scan.log")"; fi
echo '{"repository": {"private": false}}' >"$work/public.json"; echo '{"repository": {"private": true}}' >"$work/private.json"
for r in org/down org/limited; do
  if [[ $(scan "$r" CodeQL GITHUB_EVENT_PATH="$work/public.json") == 'github true' ]] && grep -q '::warning::.*running CodeQL, as public' "$work/scan.log"; then
    pass "code scanning: CodeQL still runs in a public repository when GitHub doesn't say ($r)"; else fail "code scanning $r CodeQL, public: $(cat "$work/scan.log")"; fi
  for e in "$work/private.json" "$work/none.json"; do
    if [[ $(scan "$r" CodeQL GITHUB_EVENT_PATH="$e") == 'github false' ]] && grep -q '::warning::CodeQL skipped this time' "$work/scan.log"; then
      pass "code scanning: CodeQL doesn't run on code that may be private without Code Security ($r, ${e##*/})"; else fail "code scanning $r CodeQL, ${e##*/}: $(cat "$work/scan.log")"; fi
  done
  if [[ $(scan "$r" 'SARIF upload') == 'github false' ]] && grep -q '::warning::SARIF upload skipped this time' "$work/scan.log"; then
    pass "code scanning: an upload is skipped then, and says why ($r)"; else fail "code scanning $r upload: $(cat "$work/scan.log")"; fi
done
if [[ $(scan org/public CodeQL GITHUB_API_URL=http://127.0.0.1:1 GITHUB_EVENT_PATH="$work/public.json") == 'github true' ]] && grep -q 'HTTP 000' "$work/scan.log"; then
  pass "code scanning: CodeQL still runs when the API can't be reached"; else fail "code scanning unreachable: $(cat "$work/scan.log")"; fi
if [[ $(scan org/private CodeQL GITHUB_EVENT_PATH="$work/public.json") == 'github false' ]]; then pass "code scanning: a clear no stays a no"; else fail "code scanning, a clear no: $(cat "$work/scan.log")"; fi
if [[ $(scan org/public CodeQL GH_TOKEN=) == 'github false' ]]; then pass "code scanning: off without a token (act)"; else fail "code scanning without a token: $(cat "$work/scan.log")"; fi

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
other=89abcdef0123456789abcdef0123456789abcdef
if rel VERSION=1.0.0 TARGET=$other >"$work/r5.log" 2>&1; then fail "another commit's release passed"
elif grep -q '::error::tag v1.0.0 is of commit 0123456789ab, not of this run.s 89abcdef0123' "$work/r5.log"; then pass "release/github on Forgejo: another commit's release fails"; else fail "other commit: $(tail -3 "$work/r5.log")"; fi
if rel VERSION=9.9.9 >"$work/r6.log" 2>&1; then fail "a release on another commit's tag passed"
elif [[ $(curl -fsS "http://127.0.0.1:$port/_state" | jq '.releases | has("v9.9.9")') == false ]]; then pass "release/github on Forgejo: another commit's tag fails before a release is made"; else fail "other tag: $(tail -3 "$work/r6.log")"; fi
if rel VERSION=1.0.0 TARGET=trunk >"$work/r7.log" 2>&1 && ! rel VERSION=1.0.0 TARGET=nope >"$work/r8.log" 2>&1 && grep -q "'nope' is not a commit or branch" "$work/r8.log"; then
  pass "release/github on Forgejo: a branch as target"; else fail "branch target: $(tail -2 "$work/r7.log" "$work/r8.log")"; fi
if rel VERSION=1.1.0-rc.1 >"$work/r3.log" 2>&1 && [[ $(curl -fsS "http://127.0.0.1:$port/_state" | jq '.releases["v1.1.0-rc.1"].prerelease') == true ]]; then
  pass "release/github on Forgejo: a pre-release"; else fail "pre-release: $(tail -3 "$work/r3.log")"; fi
if rel VERSION=2.0.0 GH_TOKEN=wrong >"$work/r4.log" 2>&1; then fail "a wrong token succeeded"
elif grep -q 'HTTP 401' "$work/r4.log"; then pass "release/github on Forgejo: a wrong token fails"; else fail "wrong token: $(tail -2 "$work/r4.log")"; fi

# jq: a PATH without it gets the pinned download.
mkdir -p "$work/bin"
for t in bash curl uname mkdir chmod mv sha256sum shasum cat grep sed rm printf dirname awk cp ln mktemp; do p=$(command -v "$t" || true); [[ -n $p ]] && ln -sf "$p" "$work/bin/$t"; done
if got=$(env -i PATH="$work/bin" RUNNER_TEMP="$RUNNER_TEMP" GITHUB_PATH="$work/path" HOME="$work" "$work/bin/bash" -c \
  "source '$root/lib/common.sh'; jq -nr '\"jq \\(1 + 1)\"'") && [[ $got == 'jq 2' ]] && grep -qx "$RUNNER_TEMP/ci-steps/bin" "$work/path" \
  && [[ $(readlink "$RUNNER_TEMP/ci-steps/bin/jq") == "$RUNNER_TEMP/ci-steps/tools/jq-1.8.2/"* ]]; then
  pass "jq fetched where it is missing"; else fail "jq download: $got"; fi

if (( fails > 0 )); then echo "$fails Forgejo check(s) failed"; cat "$work/stub.out"; exit 1; fi
echo "all Forgejo checks passed"
