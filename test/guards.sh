#!/usr/bin/env bash
# Inputs and files that must not pass unnoticed, against fakes: a missing lockfile (vuln-scan/node, setup/node), a
# version cargo doesn't take (release/crate), no manifests (deploy/kubernetes), a trivy.yaml in the scanned repository
# (vuln-scan/common), a config, version or file the tool would not have used (lint/docker, static-analysis/node,
# release/nuget, build/android), URLs that only look like localhost, secrets with a % in the log, secrets among a program's
# arguments, the commit a GoReleaser tag is made on, and the release rescan.yml picks.
set -euo pipefail
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
work=$(mktemp -d); work=$(cd "$work" && pwd -P)
trap 'rm -rf "$work"' EXIT
fails=0
pass() { echo "ok: $*"; }
fail() { echo "FAIL: $*"; fails=$((fails + 1)); }
mkdir "$work/bin" "$work/rt"
export RUNNER_TEMP=$work/rt CALLS=$work/calls
# action ACTION DIR [VAR=value...]: the first script of ACTION's action.yml, as the runner runs it.
action() {
  local a=$1 d=$2; shift 2
  awk '/^      run: \|/ { on = 1; next } on && /^    [^ ]/ { exit } on { sub(/^        /, ""); print }' "$root/$a/action.yml" >"$work/step.sh"
  : >"$work/out"; : >"$CALLS"
  (cd "$d" && env PATH="$work/bin:$PATH" GITHUB_ACTION_PATH="$root/$a" GITHUB_OUTPUT="$work/out" "$@" "$BASH" -e -o pipefail "$work/step.sh") >"$work/log" 2>&1
}
o() { sed -n "s/^$1=//p" "$work/out" | tail -1; }
# refused NAME TEXT CMD...: CMD fails and says TEXT.
refused() {
  local name=$1 text=$2; shift 2
  if "$@"; then fail "$name: passed: $(tail -2 "$work/log")"; elif grep -qF -- "$text" "$work/log"; then pass "$name"; else fail "$name: $(tail -3 "$work/log")"; fi
}

# --- the lockfile: this directory's, or the workspace's it belongs to
# shellcheck disable=SC2016 # the fake's own variables
for t in npm pnpm yarn; do printf '#!/bin/sh\necho "%s $*" >>"$CALLS"\n' "$t" >"$work/bin/$t"; done
chmod +x "$work/bin/"*
r=$work/repo; mkdir -p "$r/.git" "$r/packages/api"; echo '{"name": "api"}' >"$r/packages/api/package.json"
audit() { action vuln-scan/node "$1" LEVEL=high PROD=false; }
node() { action setup/node "$1" NODE_VERSION=24; }
echo '{"name": "root"}' >"$r/package.json"
refused "vuln-scan/node without a lockfile" 'no lockfile in' audit "$r/packages/api"
[[ ! -s $CALLS ]] || fail "it ran $(cat "$CALLS")"
touch "$r/package-lock.json"
refused "a lockfile further up that isn't a workspace's says nothing about this package" 'no lockfile in' audit "$r/packages/api"
echo '{"name": "root", "workspaces": ["packages/*"]}' >"$r/package.json"
if audit "$r/packages/api" && grep -qx 'npm audit --audit-level=high' "$CALLS" && node "$r/packages/api" && [[ $(o pm) == npm && $(o lockfile) == "$r/package-lock.json" ]]; then
  pass "an npm workspace: the lockfile is at its root"; else fail "npm workspace: $(cat "$work/log" "$work/out")"; fi
rm "$r/package-lock.json"; touch "$r/yarn.lock" "$r/.yarnrc.yml"
if node "$r/packages/api" && [[ $(o pm) == yarn-berry ]] && rm "$r/.yarnrc.yml" && node "$r/packages/api" && [[ $(o pm) == yarn ]]; then
  pass "a yarn workspace, berry and classic"; else fail "yarn workspace: $(cat "$work/log" "$work/out")"; fi
rm "$r/yarn.lock"; echo '{"name": "root"}' >"$r/package.json"; touch "$r/pnpm-lock.yaml" "$r/pnpm-workspace.yaml"
if node "$r/packages/api" && [[ $(o pm) == pnpm ]]; then pass "a pnpm workspace"; else fail "pnpm workspace: $(cat "$work/log" "$work/out")"; fi
touch "$r/packages/api/package-lock.json"
if node "$r/packages/api" && [[ $(o pm) == npm && $(o lockfile) == "$r/packages/api/package-lock.json" ]]; then
  pass "a package's own lockfile comes first"; else fail "own lockfile: $(cat "$work/log" "$work/out")"; fi
rm -r "$r/packages/api/package-lock.json"; mv "$r/pnpm-lock.yaml" "$r/pnpm-workspace.yaml" "$work/"
refused "nothing above the repository is read" 'no lockfile in' node "$r/packages/api"

# --- the version cargo would publish. The fake reads Cargo.toml as cargo does: [package] only, both kinds of quotes.
cat >"$work/bin/cargo" <<'FAKE'
#!/bin/sh
[ "$1" = metadata ] || { echo "cargo $*" >>"$CALLS"; exit 0; }
v=$(awk '/^\[/ { p = ($0 ~ /^\[package\]/) } p && /^ *version/ { gsub(/^[^"\047]*["\047]|["\047].*$/, ""); print; exit }' Cargo.toml)
jq -n --arg m "$PWD/Cargo.toml" --arg v "${WORKSPACE_VERSION:-$v}" --arg first "${FIRST_CRATE:-}" \
  '{packages: ((if $first == "" then [] else [{name: "aaa", version: "0.1.0", manifest_path: $first}] end) + [{name: "fixture", version: $v, manifest_path: $m}])}'
FAKE
chmod +x "$work/bin/cargo"; mkdir "$work/crate"
# shellcheck disable=SC2120 # refused passes them
crate() { cat >"$work/crate/Cargo.toml"; action release/crate "$work/crate" VERSION=1.2.3 PACKAGE='' VERIFY=false "$@"; }
dep=$'\n[dependencies.serde]\nversion = "1.0.0"\n'
for q in '"' "'"; do
  # shellcheck disable=SC2119
  if crate <<<"[package]"$'\n'"name = ${q}fixture${q}"$'\n'"version = ${q}0.1.0${q}  # set by CI$dep" && [[ $(o crate) == fixture@1.2.3 ]] \
    && grep -qx 'version = "1.2.3"  # set by CI' "$work/crate/Cargo.toml" && grep -qx 'version = "1.0.0"' "$work/crate/Cargo.toml"; then
    pass "release/crate: version = ${q}0.1.0${q}"; else fail "crate, $q: $(cat "$work/log" "$work/crate/Cargo.toml")"; fi
done
for w in 'version.workspace = true' 'version = { workspace = true }'; do
  refused "release/crate: $w" 'inherits its version from the workspace' crate <<<"[package]"$'\n'"name = \"fixture\""$'\n'"$w$dep"
  grep -qx 'version = "1.0.0"' "$work/crate/Cargo.toml" || fail "it changed a dependency's version"
done
refused "release/crate: a version cargo still reads differently" 'cargo still reads 0.1.0, not 1.2.3' crate WORKSPACE_VERSION=0.1.0 <<<$'[package]\nname = "fixture"\nversion = "0.1.0"'
# In a workspace cargo lists every crate, from every directory.
mkdir "$work/aaa"; aaa=$'[package]\nname = "aaa"\nversion = "0.1.0"'; echo "$aaa" >"$work/aaa/Cargo.toml"
if crate FIRST_CRATE="$work/aaa/Cargo.toml" <<<$'[package]\nname = "fixture"\nversion = "0.1.0"' && [[ $(o crate) == fixture@1.2.3 && $(cat "$work/aaa/Cargo.toml") == "$aaa" ]] \
  && grep -qx 'version = "1.2.3"' "$work/crate/Cargo.toml"; then pass "release/crate in a workspace: this directory's crate"; else fail "workspace crate: $(cat "$work/log" "$work/out" "$work/aaa/Cargo.toml")"; fi
refused "release/crate: a package the workspace doesn't have" 'no package nope: set package' crate PACKAGE=nope <<<$'[package]\nname = "fixture"\nversion = "0.1.0"'

# --- release/nuget: what dotnet pack made is the version asked for
# shellcheck disable=SC2016 # the fake's own variables
printf '#!/bin/sh\nfor o; do :; done\nmkdir -p "$o"; for p in $PACKS; do touch "$o/$p"; done\n' >"$work/bin/dotnet"; chmod +x "$work/bin/dotnet"
nuget() { action release/nuget "$work" VERSION="$1" PACKAGE_DIR="${3:-}" PACKS="$2"; }
if nuget 2.0.0-RC.1+build.5 'Lib.2.0.0-rc.1.nupkg Lib.2.0.0-rc.1.symbols.nupkg' && ! grep -q warning "$work/log"; then pass "release/nuget: the version asked for"; else fail "nuget: $(cat "$work/log")"; fi
refused "release/nuget: a project with a version of its own" 'no package has version 2.0.0: Lib.1.0.0.nupkg' nuget 2.0.0 Lib.1.0.0.nupkg
mkdir "$work/pkgs"; touch "$work/pkgs/Lib.12.0.0.nupkg"
refused "release/nuget: prebuilt packages of another version" 'no package has version 2.0.0: Lib.12.0.0.nupkg' nuget 2.0.0 '' "$work/pkgs"
if nuget 2.0.0 'A.2.0.0.nupkg B.1.0.0.nupkg' && grep -q '^::warning::not version 2.0.0: B.1.0.0.nupkg' "$work/log"; then pass "release/nuget: one of several packages keeps its own version: a warning"; else fail "nuget, two: $(cat "$work/log")"; fi

# --- static-analysis/node without a typecheck script. The fake tsc prints a config, and otherwise its arguments.
# shellcheck disable=SC2016
printf '#!/bin/sh\n[ "$*" = "--no-install tsc --showConfig" ] && { echo "$TSCONFIG"; exit "${TSC_RC:-0}"; }\necho "$*" >>"$CALLS"\n' >"$work/bin/npx"; chmod +x "$work/bin/npx"
typecheck() { : >"$CALLS"; env PATH="$work/bin:$PATH" "$@" "$root/lib/typecheck.sh" >"$work/log" 2>&1 && cat "$CALLS"; }
if [[ $(typecheck TSCONFIG='{"files": [], "references": [{"path": "./tsconfig.app.json"}]}') == '--no-install tsc --build' ]] \
  && [[ $(typecheck TSCONFIG='{"files": ["./a.ts"]}') == '--no-install tsc --noEmit' && $(typecheck TSCONFIG='error TS18003: No inputs' TSC_RC=2) == '--no-install tsc --noEmit' ]]; then
  pass "typecheck: a list of projects is built, anything else only checked"; else fail "typecheck: $(cat "$work/log" "$CALLS")"; fi

# --- build/android: where Gradle puts what it builds. The fake writes the files in OUT; aapt2 reads the version back.
app=$work/android; mkdir -p "$app/app" "$work/sdk/build-tools/36.0.0"; touch "$app/settings.gradle"
# shellcheck disable=SC2016
printf '#!/bin/sh\nfor f in $OUT; do mkdir -p "app/build/outputs/$(dirname "$f")"; echo "$f" >"app/build/outputs/$f"; done\n' >"$app/gradlew"
printf '#!/bin/sh\necho "package: name='"'dev.fixture' versionCode='7' versionName='1.4.0'"'"\n' >"$work/sdk/build-tools/36.0.0/aapt2"
chmod +x "$app/gradlew" "$work/sdk/build-tools/36.0.0/aapt2"
apk() { # FLAVOR OUT
  rm -rf "$app/app/build"; : >"$work/out"
  (cd "$app" && env ANDROID_HOME="$work/sdk" GITHUB_STEP_SUMMARY="$work/summary" GITHUB_OUTPUT="$work/out" FLAVOR="$1" OUT="$2" FORMAT=apk VERSION=1.4.0 BUILD_NUMBER=7 "$root/build/android/build.sh") >"$work/log" 2>&1
}
if apk huawei 'apk/huawei/release/app-huawei-release.apk' && [[ $(o apk) == */dev.fixture-1.4.0-7-huawei.apk ]] && ! grep -q warning "$work/log" \
  && apk '' 'apk/release/app-release.apk' && [[ $(o apk) == */dev.fixture-1.4.0-7.apk ]] && ! grep -q warning "$work/log"; then
  pass "build/android: the APK of a flavor, and without one"; else fail "apk: $(cat "$work/log")"; fi
refused "build/android: no APK of this flavor" 'Gradle wrote no .apk for variant huaweiRelease' apk huawei 'apk/huaweiPro/release/app-huaweiPro-release.apk apk/huawei/debug/app-huawei-debug.apk'
if apk '' 'apk/release/app-arm64-v8a-release.apk apk/release/app-universal-release.apk' && grep -q '^::warning::Gradle wrote several' "$work/log" && grep -q universal "$(o apk)"; then
  pass "build/android: of several APKs the universal one, with a warning"; else fail "splits: $(cat "$work/log")"; fi

# --- lint/docker: the config reaches hadolint
cat >"$work/bin/docker" <<'FAKE'
#!/bin/sh
echo "docker $*" >>"$CALLS"
case $1 in create) echo c1 ;; cp) [ -z "$CP_FAILS" ] && cat "$2" >>"$CALLS" ;; start) cat >/dev/null; echo '-:1 DL3006 warning: x'; exit "${LINT_RC:-0}" ;; esac
FAKE
chmod +x "$work/bin/docker"; mkdir "$work/df"; echo 'FROM alpine' >"$work/df/Dockerfile"
hadolint() { action lint/docker "$work/df" DOCKERFILES=Dockerfile THRESHOLD=warning CP_FAILS= "$@"; }
if hadolint && ! grep -qE -- '--config|docker cp' "$CALLS" && grep -q '^Dockerfile:1 DL3006' "$work/log"; then pass "lint/docker without a config"; else fail "hadolint: $(cat "$work/log" "$CALLS")"; fi
echo 'ignored: [DL3006]' >"$work/df/.hadolint.yaml"
if hadolint && grep -q '^docker create .* hadolint --config /hadolint.yaml ' "$CALLS" && grep -q '^ignored: \[DL3006\]' "$CALLS"; then pass "lint/docker: .hadolint.yaml is used"; else fail "hadolint config: $(cat "$work/log" "$CALLS")"; fi
if hadolint LINT_RC=1; then fail "lint/docker hid a finding"; elif hadolint CP_FAILS=1; then fail "lint/docker passed without its config"; else pass "lint/docker: a finding fails, and so does a config that can't be passed on"; fi
rm "$work/bin/docker"

# --- deploy/kubernetes
cat >"$work/bin/kubectl" <<'FAKE'
#!/bin/sh
echo "kubectl $*" >>"$CALLS"
[ "$1" != apply ] || echo '{"kind": "Deployment", "metadata": {"name": "web", "namespace": "prod"}}'
FAKE
chmod +x "$work/bin/kubectl"; echo '{}' >"$work/web.yaml"
k8s() { action deploy/kubernetes "$work" NAMESPACE='' TIMEOUT=60s WAIT=true FIELD_MANAGER=ci MANIFESTS="$1"; }
refused "deploy/kubernetes with empty manifests" 'nothing was applied' k8s $'\n\n'
refused "deploy/kubernetes with no manifests" 'nothing was applied' k8s ''
if k8s web.yaml && grep -q '^kubectl rollout status -n prod Deployment/web' "$CALLS"; then pass "deploy/kubernetes applies and waits"; else fail "kubernetes: $(cat "$work/log")"; fi

# --- a repository can't configure its own scan. The fake docker shows how Trivy and gitleaks are called.
cat >"$work/bin/docker" <<'FAKE'
#!/bin/sh
echo "docker $*" >>"$CALLS"
case "$*" in *sarif*) echo '{"runs": []}' ;; *json*) echo '{}' ;; esac
FAKE
chmod +x "$work/bin/docker"; mkdir "$work/scan"; echo 'scan: {skip-files: [secret.txt]}' >"$work/scan/trivy.yaml"
: >"$CALLS"
if (cd "$work/scan" && env PATH="$work/bin:$PATH" GITHUB_OUTPUT="$work/out" GITHUB_STEP_SUMMARY="$work/summary" SCAN_PATH=. SCANNERS=vuln,misconfig SEVERITY=HIGH IGNORE_UNFIXED=true HISTORY=false \
  "$root/vuln-scan/common/scan.sh") >"$work/log" 2>&1 && (( $(grep -c 'aquasec/trivy' "$CALLS") == 3 )) \
  && ! grep 'aquasec/trivy' "$CALLS" | grep -v -- '--config /dev/null' >/dev/null && grep -q '^::warning file=trivy.yaml::' "$work/log"; then
  pass "vuln-scan/common: a trivy.yaml is not read, and says so"; else fail "trivy.yaml: $(cat "$work/log" "$CALLS" | tail -8)"; fi

# --- URLs, masks
argocd() { env SERVER="$1" TOKEN=t APP=web DIGEST="sha256:$(printf '%064d' 1)" REVISION='' TIMEOUT=0 APP_NAMESPACE='' GITHUB_OUTPUT="$work/out" "$root/deploy/argocd-wait/wait.sh" >"$work/log" 2>&1; }
for u in http://localhost.evil.example http://127.0.0.1:x@evil.example http://argocd.example https://user@argocd.example; do
  refused "deploy/argocd-wait: $u" 'server must be an https:// URL' argocd "$u"
done
vault() { env VAULT_URL="$1" METHOD=none GITHUB_ENV="$work/env" "$root/auth/vault/vault.sh" >"$work/log" 2>&1 || true; }
vault http://vault.corp.example:8200; if grep -q '^::warning::url is not https' "$work/log"; then pass "auth/vault warns about http"; else fail "vault http: $(cat "$work/log")"; fi
for u in https://vault.corp.example http://127.0.0.1:8200; do
  vault "$u"; if grep -q '::warning::url' "$work/log"; then fail "vault warns about $u"; else pass "auth/vault doesn't warn about $u"; fi
done
# shellcheck disable=SC2016 # expanded by the inner bash
got=$("$BASH" -c 'source "$1/lib/common.sh"; mask "$2"' _ "$root" $'postgres://u:p%25w@h/db\nline 2')
if [[ $got == $'::add-mask::postgres://u:p%2525w@h/db\n::add-mask::line 2' ]]; then pass "a secret with a % is masked as it is"; else fail "mask: $got"; fi

# --- secrets reach programs on stdin, in the environment or in files, never as arguments, and still arrive. The fake curl
# and a wrapper of the real jq log their arguments; curl's stdin (headers, config) and body files go to $SENT.
real_jq=$(command -v jq); export SENT=$work/sent real_jq
cat >"$work/bin/jq" <<'FAKE'
#!/bin/sh
echo "jq $*" >>"$CALLS"
exec "$real_jq" "$@"
FAKE
cat >"$work/bin/curl" <<'FAKE'
#!/bin/sh
echo "curl $*" >>"$CALLS"
out='' w=''
for a in "$@"; do last=$a; done
while [ $# -gt 0 ]; do
  case $1 in
    -o) out=$2; shift ;;
    -w) w=$2; shift ;;
    -H | -K) case $2 in @/dev/fd/*) cat "${2#@}" >>"$SENT" ;; @- | -) cat >>"$SENT" ;; esac; shift ;;
    --data | --data-binary) case $2 in @-) cat >>"$SENT" ;; @*) cat "${2#@}" >>"$SENT"; echo >>"$SENT" ;; esac; shift ;;
  esac
  shift
done
body=$("$real_jq" -cn --arg u "$last" 'env.REPLIES // "{}" | fromjson | (to_entries | map(select(.key as $k | $u | endswith($k))) | .[0].value) // {}')
if [ -n "$out" ]; then printf '%s' "$body" >"$out"; else printf '%s' "$body"; fi
case $w in '') ;; *n*%*) printf '\n200' ;; *) printf 200 ;; esac
FAKE
chmod +x "$work/bin/jq" "$work/bin/curl"
# shellcheck disable=SC2016 # the fake's own variables
printf '#!/bin/sh\necho "kubectl $*" >>"$CALLS"\n[ "$2" != current-context ] || echo ci\n' >"$work/bin/kubectl"
# hidden NAME EXPECTED VAR=value... SCRIPT: SCRIPT passes, EXPECTED went to curl, and no argument holds "s3cret".
hidden() {
  local name=$1 want=$2; shift 2
  : >"$CALLS"; : >"$SENT"
  if ! (cd "$work" && env PATH="$work/bin:$PATH" GITHUB_ENV="$work/env" GITHUB_OUTPUT="$work/out" GITHUB_STEP_SUMMARY="$work/summary" \
    GITHUB_SERVER_URL=https://github.com GITHUB_REPOSITORY=acme/app GITHUB_RUN_ID=1 GITHUB_API_URL=https://api.example.test "$@") >"$work/log" 2>&1; then
    fail "$name: $(tail -3 "$work/log")"
  elif grep -F s3cret "$CALLS" >"$work/leak"; then fail "$name: a secret among the arguments: $(head -1 "$work/leak" | cut -c1-200)"
  elif [[ ! -s $CALLS ]] || ! grep -qF -- "$want" "$SENT"; then fail "$name: '$want' wasn't sent: $(cat "$SENT" "$CALLS" | head -5)"
  else pass "$name: no secret on a command line"; fi
}
login='{"/login": {"auth": {"client_token": "s3cret-token", "lease_duration": 60}}, "/login/u": {"auth": {"client_token": "s3cret-token", "lease_duration": 60}}, "/secret/data/app": {"data": {"data": {"k": "v"}, "metadata": {}}}}'
hidden "auth/vault approle" '"secret_id": "s3cret-id"' REPLIES="$login" VAULT_URL=https://vault.example.test METHOD=approle ROLE_ID=r SECRET_ID=s3cret-id \
  SECRETS='secret/data/app k | K' "$root/auth/vault/vault.sh"
grep -qx 'X-Vault-Token: s3cret-token' "$SENT" || fail "auth/vault: the token wasn't sent with the read"
hidden "auth/vault userpass" '"password": "s3cret-pw"' REPLIES="$login" VAULT_URL=https://vault.example.test METHOD=userpass USERNAME=u PASSWORD=s3cret-pw "$root/auth/vault/vault.sh"
hidden "auth/cleanup" 'X-Vault-Token: s3cret-token' "$root/auth/cleanup/cleanup.sh"
hidden "auth/oidc-exchange" 'client_secret=s3cret-cs' REPLIES='{"/token": {"access_token": "s3cret-at"}}' TOKEN_URL=https://idp.example.test/token \
  GRANT_TYPE=client-credentials CLIENT_ID=c CLIENT_SECRET=s3cret-cs CLIENT_AUTH=secret-post "$root/auth/oidc-exchange/exchange.sh"
hidden "notify/webhook" 'url = "https://hooks.slack.com/s3cret"' WEBHOOKS=https://hooks.slack.com/s3cret STATUS=success TITLE=t DETAILS='' URL='' "$root/notify/webhook/notify.sh"
hidden "lib/forge.sh" 'Authorization: Bearer s3cret-gh' WHAT=CodeQL GH_TOKEN=s3cret-gh "$root/lib/forge.sh"
# shellcheck disable=SC2016 # expanded by the inner bash
hidden "deploy/terraform's API calls" 'Authorization: Bearer s3cret-gh' GH_TOKEN=s3cret-gh "$BASH" -c \
  'source "$1/lib/common.sh"; source "$1/deploy/terraform/lib.sh"; x=$(gh_api POST /x --data-binary @- <<<"the body"); echo "$x"' _ "$root"
grep -qx 'the body' "$SENT" || fail "gh_api: the body on stdin wasn't sent"
# shellcheck disable=SC2016 # expanded by the inner bash
hidden "the stores' API calls" 'Authorization: Bearer s3cret-st' "$BASH" -c \
  'source "$1/lib/common.sh"; source "$1/lib/store.sh"; API_HEADERS=("client_id: c" "Authorization: Bearer s3cret-st"); api POST https://x.example.test/y "{\"client_secret\": \"s3cret-cs\"}"' _ "$root"
{ grep -qx 'client_id: c' "$SENT" && grep -q '"s3cret-cs"' "$SENT"; } || fail "store api: $(cat "$SENT")"
: >"$CALLS"
if (cd "$work" && env PATH="$work/bin:$PATH" GITHUB_ENV="$work/env" GITHUB_OUTPUT="$work/out" METHOD=token SERVER=https://k8s.example.test TOKEN=s3cret-sa \
  CA=$'-----BEGIN CERTIFICATE-----\nabc\n-----END CERTIFICATE-----' NAMESPACE='' "$root/auth/kubernetes/kubernetes.sh") >"$work/log" 2>&1 \
  && ! grep -qF s3cret "$CALLS" && [[ $("$real_jq" -r '"\(.users[0].user.token) \(.clusters[0].cluster | .server + " " + (."certificate-authority-data" | @base64d | split("\n")[1]))"' "$RUNNER_TEMP/ci-steps/kubeconfig") == 's3cret-sa https://k8s.example.test abc' ]]; then
  pass "auth/kubernetes token: no secret on a command line"; else fail "kubernetes token: $(cat "$work/log" "$CALLS" | tail -5)"; fi

# --- steps of the standard pipelines. step FILE LINE: the script of the step that has LINE.
step() { awk -v l="$2" '!on && index($0, l) { on = 1; next } on == 1 && /^ *run: \|/ { on = 2; next } on == 2 && !d { match($0, /^ */); d = RLENGTH }
  on == 2 && /[^ ]/ { match($0, /^ */); if (RLENGTH < d) exit } on == 2 { print substr($0, d + 1) }' "$root/.github/workflows/$1" >"$work/step.sh"; [[ -s $work/step.sh ]] || fail "$1: no step '$2'"; }
# go.yml: GoReleaser's tag, on this run's commit
cat >"$work/bin/gh" <<'FAKE'
#!/bin/sh
echo "gh $*" >>"$CALLS"
case "$2" in */commits/tags/*) [ -n "$TAGGED" ] || exit 1; echo "$TAGGED" ;; esac
FAKE
chmod +x "$work/bin/gh"; git init -q "$work/gorepo"
git -C "$work/gorepo" -c user.name=t -c user.email=t@example.test commit -q --allow-empty -m x; sha=$(git -C "$work/gorepo" rev-parse HEAD)
step go.yml 'name: tag this commit'
gotag() { : >"$CALLS"; (cd "$work/gorepo" && env PATH="$work/bin:$PATH" TAG=v1.2.3 GITHUB_REPOSITORY=acme/app GITHUB_SHA="$sha" "$@" "$BASH" -e -o pipefail "$work/step.sh") >"$work/log" 2>&1; }
create="gh api repos/acme/app/git/refs -f ref=refs/tags/v1.2.3 -f sha=$sha"
if gotag TAGGED='' DRY_RUN=false && grep -qF "$create" "$CALLS" && [[ $(git -C "$work/gorepo" rev-parse v1.2.3) == "$sha" ]]; then
  pass "go.yml creates the tag on GitHub, on this commit"; else fail "go tag: $(cat "$work/log" "$CALLS")"; fi
if gotag TAGGED="$sha" DRY_RUN=false && ! grep -q git/refs "$CALLS"; then pass "go.yml: the tag is there already"; else fail "go tag exists: $(cat "$work/log" "$CALLS")"; fi
refused "go.yml: the tag is another commit's" 'this commit was not released' gotag TAGGED="$(printf '%040d' 7)" DRY_RUN=false
if gotag TAGGED='' DRY_RUN=true && [[ ! -s $CALLS ]]; then pass "go.yml: a dry run asks GitHub for nothing"; else fail "go tag dry run: $(cat "$CALLS")"; fi
# rescan.yml: which release's image
step rescan.yml 'id: ref'
rescan() { # TAG-PREFIX, the latest release, the list
  : >"$work/out"; : >"$CALLS"
  env PATH="$work/bin:$PATH" IMAGE=ghcr.io/acme/api TAG='' PREFIX="$1" USERNAME='' GH_TOKEN=t API=https://api.example.test REPO=acme/app GITHUB_OUTPUT="$work/out" \
    REPLIES="{\"/latest\": $2, \"per_page=100\": $3}" "$BASH" -e -o pipefail "$work/step.sh" >"$work/log" 2>&1
}
if rescan v '{"tag_name": "v3.1.0"}' '[]' && [[ $(o image) == ghcr.io/acme/api:3.1.0 ]]; then pass "rescan.yml: the latest release"; else fail "rescan: $(cat "$work/log" "$work/out")"; fi
if rescan api/v '{"tag_name": "web/v3.1.0"}' '[{"tag_name": "web/v3.1.0"}, {"tag_name": "api/v2.1.0-rc.1", "prerelease": true}, {"tag_name": "api/v2.0.0"}]' && [[ $(o image) == ghcr.io/acme/api:2.0.0 ]]; then
  pass "rescan.yml in a monorepo: this project's newest release"; else fail "rescan monorepo: $(cat "$work/log" "$work/out")"; fi
refused "rescan.yml: another project's releases only" 'no GitHub release api/vX.Y.Z' rescan api/v '{"tag_name": "web/v3.1.0"}' '[{"tag_name": "web/v3.1.0"}]'

# mobile-release.yml: each store has the names it needs before anything is released
step mobile-release.yml 'name: check inputs'
stores() { env STORES="$1" PACKAGE_NAME="$2" APPGALLERY_PACKAGE_NAME="$3" BUNDLE_ID="$4" "$BASH" -e -o pipefail "$work/step.sh" >"$work/log" 2>&1; }
if stores 'google-play, appgallery' com.acme.app com.acme.app.huawei '' && stores appgallery '' com.acme.app.huawei '' && stores app-store '' '' com.acme.app; then
  pass "mobile-release.yml: a package name for each store"; else fail "mobile-release stores: $(cat "$work/log")"; fi
refused "mobile-release.yml: Google Play without its package name" 'store google-play needs package-name' stores google-play '' com.acme.app.huawei ''
refused "mobile-release.yml: AppGallery without one" 'store appgallery needs package-name' stores appgallery '' '' ''

# --- no checkout, no tree; and a process that has ended isn't running
# shellcheck disable=SC2016 # expanded by the inner bash
if got=$(cd "$work/scan" && GIT_CEILING_DIRECTORIES=$work "$BASH" -c 'source "$1/lib/common.sh"; t=$(tree_tag) || exit 1; echo "$t"' _ "$root" 2>/dev/null); then fail "tree_tag without a repository: '$got'"
else pass "release/docker-promote notices a missing checkout"; fi
if [[ -r /proc/self/status ]]; then
  # shellcheck disable=SC2016 # expanded by the inner bash
  ("$BASH" -c 'sleep 0 & echo $! >"$1"; exec sleep 5' _ "$work/pid") & parent=$!
  sleep 1; p=$(cat "$work/pid")
  # shellcheck disable=SC2016 # expanded by the inner bash
  got=$("$BASH" -c 'source "$1/lib/common.sh"; proc_name "$2"' _ "$root" "$p")
  if [[ -d /proc/$p && -z $got ]]; then pass "a zombie doesn't count as running"; else fail "zombie $p: '$got' ($(ls -d "/proc/$p" 2>&1))"; fi
  kill "$parent" 2>/dev/null || true
fi

if (( fails )); then echo "$fails check(s) failed"; exit 1; fi
echo "all guard checks passed"
