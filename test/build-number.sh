#!/usr/bin/env bash
# version/build-number: the build number of a source tree on a history of any length (git log must not die of SIGPIPE
# when the commit is found early), and the check that CD built the version about to be released, against a fake curl.
set -euo pipefail
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
fails=0
pass() { echo "ok: $*"; }
fail() { echo "FAIL: $*"; fails=$((fails + 1)); }
out() { sed -n "s/^$1=//p" "$work/out" | tail -1; }

# repo N: a repository with N commits on main, each with its own tree.
repo() {
  local r=$work/r$1 i=1
  git init -q -b main "$r"
  while [[ $i -le $1 ]]; do
    printf 'commit refs/heads/main\ncommitter t <t@example.invalid> %s +0000\ndata 1\nx\nM 100644 inline f\ndata %s\n%s\n' "$((1700000000 + i))" "${#i}" "$i"
    i=$((i + 1))
  done | git -C "$r" fast-import --quiet
  git -C "$r" reset -q --hard
}
# run REPO [VAR=value...]: the action's script in that repository.
run() {
  local r=$1; shift
  : >"$work/out"
  (cd "$work/$r" && env PATH="$work/bin:$PATH" WORK="$work" RUNNER_TEMP="$work" GITHUB_OUTPUT="$work/out" "$@" \
    "$BASH" "$root/version/build-number/build-number.sh") >"$work/log" 2>&1
}

for n in 3 100 1000; do
  repo "$n"
  bad=0
  for _ in 1 2 3 4 5 6 7 8; do run "r$n" && [[ $(out build-number) == "$n" ]] || bad=$((bad + 1)); done
  if [[ $bad == 0 ]]; then pass "$n commits, the newest one: build number $n, 8 times out of 8"; else fail "$n commits: failed $bad times out of 8: $(tail -2 "$work/log")"; fi
done
git -C "$work/r100" checkout -q --detach main~60
if run r100 OFFSET=1000 && [[ $(out build-number) == 1040 && $(out commit) == "$(git -C "$work/r100" rev-parse main~60)" ]]; then
  pass "an older commit, with an offset"; else fail "older commit: $(cat "$work/log")"; fi
git -C "$work/r3" switch -qc other && echo new >"$work/r3/f"
git -C "$work/r3" -c user.name=t -c user.email=t@example.invalid commit -qam new
if run r3; then fail "a tree CD never built: passed"; elif grep -q 'CD never built it' "$work/log"; then pass "a tree CD never built fails"
else fail "a tree CD never built: $(cat "$work/log")"; fi

# --- the version CD recorded. The fake curl answers from files named after the path, HTTP 500 without one.
mkdir "$work/bin"
cat >"$work/bin/curl" <<'FAKE'
#!/bin/sh
o=
while [ $# -gt 0 ]; do case $1 in -o) o=$2; shift ;; https://*) u=$1 ;; esac; shift; done
f=$WORK/api/$(printf '%s' "${u##*/actions/}" | tr '/?&=' '____')
if [ -f "$f" ]; then cat "$f" >"$o"; printf 200; else printf 500; fi
FAKE
chmod +x "$work/bin/curl"
sha=$(git -C "$work/r1000" rev-parse HEAD)
# cd_built NAMES...: the artifacts of the second of two runs on that commit.
cd_built() {
  rm -rf "$work/api" && mkdir "$work/api"
  local own='"head_repository": {"full_name": "o/r"}, "repository": {"full_name": "o/r"}'
  echo "{\"workflow_runs\": [{\"id\": 1, \"event\": \"push\", \"head_branch\": \"main\", $own}, {\"id\": 2, \"event\": \"${EVENT:-push}\", \"head_branch\": \"${BRANCH:-main}\", $own}]}" >"$work/api/runs_head_sha_${sha}_per_page_100"
  echo '{"artifacts": [{"name": "sarif"}]}' >"$work/api/runs_1_artifacts_per_page_100"
  printf '%s\n' "$@" | jq -R '{name: .}' | jq -s '{artifacts: .}' >"$work/api/runs_2_artifacts_per_page_100"
}
v() { run r1000 GITHUB_REPOSITORY=o/r GITHUB_API_URL=https://api.example.test GH_TOKEN=t "VERSION=$1"; }
cd_built android-signed mobile-version-1.4.0
if v 1.4.0 && [[ $(out build-number) == 1000 ]] && grep -q 'CD built it as version 1.4.0' "$work/log"; then pass "the version CD built passes"
else fail "the version CD built: $(cat "$work/log")"; fi
if v 1.4.0-3; then pass "a pre-release of it passes: the builds carry X.Y.Z"; else fail "1.4.0-3: $(cat "$work/log")"; fi
if v 1.5.0; then fail "another version than CD built: passed"
elif grep -q 'CD built version 1.4.0 of this source, not 1.5.0' "$work/log" && [[ ! -s $work/out ]]; then pass "another version than CD built fails, with no outputs"
else fail "another version: $(cat "$work/log")"; fi
if v 1.4; then fail "1.4 passed as a version"; else pass "a version that isn't X.Y.Z fails"; fi
cd_built android-signed
if v 1.5.0 && grep -q '::warning::CD recorded no version' "$work/log"; then pass "no record (an older ci-steps built it): a warning"
else fail "no record: $(cat "$work/log")"; fi
# A pull request from main into another branch has main's commit as its head, and workflows of its own.
for e in "pull_request main" "push other"; do
  EVENT=${e% *} BRANCH=${e#* } cd_built mobile-version-1.5.0
  if v 1.5.0 && grep -q '::warning::CD recorded no version' "$work/log"; then pass "the version of a $e run isn't CD's"; else fail "$e: $(cat "$work/log")"; fi
done
cd_built android-signed
rm "$work/api/runs_2_artifacts_per_page_100"
if v 1.4.0; then fail "artifacts that can't be listed: passed"; else pass "artifacts that can't be listed fail"; fi
rm -r "$work/api"
if v 1.4.0; then fail "runs that can't be listed: passed"; elif grep -q 'actions: read' "$work/log"; then pass "runs that can't be listed fail, naming the permission"
else fail "runs that can't be listed: $(cat "$work/log")"; fi

if (( fails )); then echo "$fails check(s) failed"; exit 1; fi
echo "all build number checks passed"
