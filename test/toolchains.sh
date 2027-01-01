#!/usr/bin/env bash
# setup/rust against a fake rustup (a failed install must fail the step) and vuln-scan/dotnet against a fake dotnet (the
# severity threshold). The self-test's rust and dotnet jobs run both for real.
set -euo pipefail
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
fails=0
pass() { echo "ok: $*"; }
fail() { echo "FAIL: $*"; fails=$((fails + 1)); }
mkdir "$work/bin" "$work/rust" "$work/pinned"; touch "$work/pinned/rust-toolchain.toml"

cat >"$work/bin/rustup" <<'FAKE'
#!/bin/sh
echo "$*" >>"$CALLS"
case "$*" in "${FAIL:-none}"*) echo "error: could not download the toolchain" >&2; exit 1 ;; esac
FAKE
printf '#!/bin/sh\necho "rustc 1.90.0 (an older one)"\n' >"$work/bin/rustc"
# shellcheck disable=SC2016 # $REPORT is for the fake
printf '#!/bin/sh\ncat "$REPORT"; exit "${LIST_RC:-0}"\n' >"$work/bin/dotnet"
chmod +x "$work/bin/"*

# The setup step's script, as the runner runs it (bash -e -o pipefail).
awk '/^      run: \|/ { on = 1; next } on && /^    [^ ]/ { exit } on { sub(/^        /, ""); print }' "$root/setup/rust/action.yml" >"$work/rust.sh"
grep -q 'rustup component add' "$work/rust.sh" || fail "could not read setup/rust's script"
rust() { # DIR [VAR=value...]
  local d=$1; shift
  : >"$work/calls"; : >"$work/out"
  (cd "$work/$d" && env PATH="$work/bin:$PATH" CALLS="$work/calls" GITHUB_ACTION_PATH="$root/setup/rust" GITHUB_OUTPUT="$work/out" \
    TOOLCHAIN=1.92.0 "$@" "$BASH" -e -o pipefail "$work/rust.sh") >"$work/log" 2>&1
}
if rust rust && [[ $(tr '\n' ';' <"$work/calls") == 'toolchain install 1.92.0 --profile minimal;default 1.92.0;component add clippy rustfmt;' ]]; then
  pass "setup/rust: installs the toolchain and makes it the default"; else fail "setup/rust: $(cat "$work/log" "$work/calls")"; fi
for f in 'toolchain install' default 'component add'; do
  if rust rust FAIL="$f"; then fail "setup/rust passed although rustup $f failed: $(cat "$work/out")"; else pass "setup/rust: a failed rustup $f fails the step"; fi
done
if rust pinned && grep -qx 'toolchain install' "$work/calls" && ! rust pinned FAIL='toolchain install'; then
  pass "setup/rust: the same with a rust-toolchain file"; else fail "setup/rust, toolchain file: $(cat "$work/log" "$work/calls")"; fi

# dotnet list package --vulnerable --format json, with one package of each severity asked for.
report() {
  jq -n --args '{version: 1, projects: [{path: "/w/App.csproj", frameworks: [{framework: "net10.0",
    topLevelPackages: [$ARGS.positional[] | {id: "Pkg.\(.)", resolvedVersion: "1.0.0", vulnerabilities: [{severity: ., advisoryurl: "https://example.test/\(.)"}]}],
    transitivePackages: [{id: "Fine", resolvedVersion: "2.0.0"}]}]}, {path: "/w/Empty.csproj"}]}' -- "$@" >"$work/report"
}
audit() { env PATH="$work/bin:$PATH" REPORT="$work/report" LEVEL="$1" "$BASH" "$root/vuln-scan/dotnet/audit.sh" >"$work/log" 2>&1; }
ok_at() { if audit "$2" && grep -q "No vulnerable packages at or above $2" "$work/log"; then pass "$1"; else fail "$1: $(cat "$work/log")"; fi; }
bad_at() { if audit "$2"; then fail "$1: passed"; elif grep -q "::error::$3 vulnerable package(s) at or above $2" "$work/log"; then pass "$1"; else fail "$1: $(cat "$work/log")"; fi; }
report; ok_at "vuln-scan/dotnet: nothing vulnerable" low
report Low Moderate
ok_at "vuln-scan/dotnet: low and moderate pass at high" high
if grep -q '^/w/App.csproj: Pkg.Low 1.0.0 Low https://example.test/Low$' "$work/log"; then pass "vuln-scan/dotnet: and are listed"; else fail "not listed: $(cat "$work/log")"; fi
bad_at "vuln-scan/dotnet: they fail at low" low 2
bad_at "vuln-scan/dotnet: only the moderate one at moderate" moderate 1
report Low High Critical
bad_at "vuln-scan/dotnet: high and critical fail at high" high 2
bad_at "vuln-scan/dotnet: only the critical one at critical" critical 1
report Severe
bad_at "vuln-scan/dotnet: an unknown severity counts as critical" critical 1
echo '{"version": 1, "problems": [{"level": "error", "text": "No assets file was found"}]}' >"$work/report"
if audit high; then fail "a report without projects passed"; else pass "vuln-scan/dotnet: a report without projects (no restore) fails"; fi
report Low; problem() { jq --arg l "$1" '.problems = [{project: "/w/App.csproj", level: $l, text: "The source has no vulnerability data"}]' "$work/report" >"$work/r" && mv "$work/r" "$work/report"; }
problem warning
if audit high && grep -q '^::warning::dotnet list package: warning: /w/App.csproj The source has no vulnerability data' "$work/log"; then pass "vuln-scan/dotnet: a source without vulnerability data is a warning"; else fail "problem: $(cat "$work/log")"; fi
problem error
if audit high; then fail "a project that was not checked passed"; elif grep -q 'could not check every project: error: /w/App.csproj' "$work/log"; then pass "vuln-scan/dotnet: a project that was not checked fails"; else fail "problem, error: $(cat "$work/log")"; fi
if audit severe; then fail "fail-on: severe passed"; elif grep -q 'fail-on must be' "$work/log"; then pass "vuln-scan/dotnet: fail-on is checked"; else fail "fail-on: $(cat "$work/log")"; fi

if (( fails > 0 )); then echo "$fails toolchain check(s) failed"; exit 1; fi
echo "all toolchain checks passed"
