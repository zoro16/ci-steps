#!/usr/bin/env bash
# curl_ok (lib/common.sh) and metrics/dora, its caller: a call counts only with a 2xx status. Some curl builds exit 0
# with --retry after a refused connection or a 404, which a fake curl replays here on any machine.
# shellcheck disable=SC2015 # "check && ok || bad": ok and bad always succeed, so only one of them runs
set -euo pipefail
cd "$(dirname "$0")/.."
root=$PWD
t=$(mktemp -d)
trap 'rm -rf "$t"' EXIT
n=0
ok() { echo "✓ $1"; }
bad() { n=$((n + 1)); echo "✗ $1"; }

# The fake: STATUS and BODY as the response, exit EXIT.
mkdir "$t/bin" "$t/rt"
cat >"$t/bin/curl" <<'FAKE'
#!/bin/sh
w=no out=
while [ $# -gt 0 ]; do
  case $1 in -o) out=$2; shift ;; -w) w=yes; shift ;; esac
  shift
done
if [ -n "$out" ]; then printf '%s' "$BODY" >"$out"; fi
if [ $w = yes ]; then printf '%s' "$STATUS"; fi
exit "$EXIT"
FAKE
chmod +x "$t/bin/curl"
# call STATUS EXIT BODY: curl_ok with that response; its stdout in $t/out.
call() {
  # shellcheck disable=SC2016 # expanded by the inner bash
  env PATH="$t/bin:$PATH" RUNNER_TEMP="$t/rt" STATUS="$1" EXIT="$2" BODY="$3" \
    "$BASH" -c 'source "$0/lib/common.sh"; curl_ok --retry 2 https://api.example.test/x' "$root" >"$t/out" 2>"$t/err"
}
call 200 0 '{"a": 1}' && [[ $(cat "$t/out") == '{"a": 1}' ]] && ok "200: the body" || bad "200: $(cat "$t/out" "$t/err")"
call 204 0 '' && [[ ! -s $t/out ]] && ok "204: no body, and passes" || bad "204: $(cat "$t/err")"
for c in "000 0" "404 0" "500 0" "302 0" "000 7" "200 18"; do
  if call "${c% *}" "${c#* }" 'error text'; then bad "status ${c% *}, curl exit ${c#* }: passed"
  elif [[ -s $t/out ]]; then bad "status ${c% *}: printed the body"
  else ok "status ${c% *}, curl exit ${c#* }: fails, no body"; fi
done
[[ -z $(ls -A "$t/rt") ]] && ok "no response files left behind" || bad "left: $(ls -A "$t/rt")"

# The real curl of this machine, on a port nothing listens on.
port=$(python3 -I -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')
# shellcheck disable=SC2016 # expanded by the inner bash
if RUNNER_TEMP="$t/rt" "$BASH" -c 'source "$0/lib/common.sh"; curl_ok --retry 2 "$1"' "$root" "http://127.0.0.1:$port/" >/dev/null 2>&1; then
  bad "the real curl, connection refused: passed"
else ok "the real curl, connection refused: fails"; fi

# metrics/dora must not turn a failed call into "no deployments".
if env PATH="$t/bin:$PATH" RUNNER_TEMP="$t/rt" STATUS=000 EXIT=0 BODY='' REPO=acme/app TOKEN=x DAYS=30 ENVIRONMENTS=prod \
  GITHUB_ACTIONS=true GITHUB_SERVER_URL=https://github.com GITHUB_API_URL=https://api.github.com GITHUB_OUTPUT="$t/o" GITHUB_STEP_SUMMARY="$t/s" \
  "$BASH" metrics/dora/dora.sh >"$t/dora" 2>&1; then bad "metrics/dora passed with every call failing: $(tail -2 "$t/dora")"
elif grep -q 'request failed: HTTP status 000' "$t/dora"; then ok "metrics/dora fails when its calls fail"
else bad "metrics/dora failed for another reason: $(tail -3 "$t/dora")"; fi

[[ $n == 0 ]] && echo "all curl_ok checks passed"
[[ $n == 0 ]]
