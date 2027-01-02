#!/usr/bin/env bash
# Inputs and files that must not pass unnoticed, against fakes: a missing lockfile (vuln-scan/node, setup/node), a
# version cargo doesn't take (release/crate), no manifests (deploy/kubernetes), a trivy.yaml in the scanned repository
# (vuln-scan/common), a config, version or file the tool would not have used (lint/docker, static-analysis/node,
# release/nuget, build/android), URLs that only look like localhost, secrets with a % in the log, secrets among a program's
# arguments, the commit a GoReleaser tag is made on, and the release rescan.yml picks.
# shellcheck disable=SC2016 # the fakes' own variables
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
[ "$1" = metadata ] || { echo "cargo $*" >>"$CALLS"; [ "$1" != publish ] || env | grep '^CARGO_REG' >>"$CALLS"; [ "$1" != publish ] || exit "${PUBLISH_RC:-0}"; exit 0; }
v=$(awk '/^\[/ { p = ($0 ~ /^\[package\]/) } p && /^ *version/ { gsub(/^[^"\047]*["\047]|["\047].*$/, ""); print; exit }' Cargo.toml)
jq -n --arg m "$PWD/Cargo.toml" --arg v "${WORKSPACE_VERSION:-$v}" --arg first "${FIRST_CRATE:-}" \
  '{target_directory: env.TARGET, packages: ((if $first == "" then [] else [{name: "aaa", version: "0.1.0", manifest_path: $first}] end) + [{name: "fixture", version: $v, manifest_path: $m, publish: ((env.PUBLISH_TO // "null") | fromjson)}])}'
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
printf '#!/bin/sh\nfor o; do :; done\nmkdir -p "$o"; for p in $PACKS; do touch "$o/$p"; done\n' >"$work/bin/dotnet"; chmod +x "$work/bin/dotnet"
nuget() { action release/nuget "$work" VERSION="$1" PACKAGE_DIR="${3:-}" PACKS="$2" IDS="${4:-}"; }
if nuget 2.0.0-RC.1+build.5 'Lib.2.0.0-rc.1.nupkg Lib.2.0.0-rc.1.symbols.nupkg' && ! grep -q warning "$work/log"; then pass "release/nuget: the version asked for"; else fail "nuget: $(cat "$work/log")"; fi
refused "release/nuget: a project with a version of its own" 'no package has version 2.0.0: Lib.1.0.0.nupkg' nuget 2.0.0 Lib.1.0.0.nupkg
mkdir "$work/pkgs"; touch "$work/pkgs/Lib.12.0.0.nupkg"
refused "release/nuget: prebuilt packages of another version" 'no package has version 2.0.0: Lib.12.0.0.nupkg' nuget 2.0.0 '' "$work/pkgs"
# Packed by another job: each package's own .nuspec has an ID of this repository.
mkdir -p "$work/nu/in"; printf '<?xml version="1.0"?>\r\n<package><metadata>\r\n<id>Acme.Api</id>\r\n<version>2.0.0</version></metadata></package>' >"$work/nu/Acme.Api.nuspec"
python3 -I -c 'import sys, zipfile; z = zipfile.ZipFile(sys.argv[2], "w"); z.write(sys.argv[1], "Acme.Api.nuspec")' "$work/nu/Acme.Api.nuspec" "$work/nu/in/Acme.Api.2.0.0.nupkg"
if nuget 2.0.0 '' "$work/nu/in" 'acme.web acme.api' && nuget 2.0.0 '' "$work/nu/in" 'Acme.*'; then pass "release/nuget: a package ID of this repository"; else fail "nuget ids: $(cat "$work/log")"; fi
refused "release/nuget: another package from the package job" "is the package 'Acme.Api', which no project here builds (Acme.Web)" nuget 2.0.0 '' "$work/nu/in" Acme.Web
if nuget 2.0.0 'A.2.0.0.nupkg B.1.0.0.nupkg' && grep -q '^::warning::not version 2.0.0: B.1.0.0.nupkg' "$work/log"; then pass "release/nuget: one of several packages keeps its own version: a warning"; else fail "nuget, two: $(cat "$work/log")"; fi

# --- static-analysis/node without a typecheck script. The fake tsc prints a config, and otherwise its arguments.
# shellcheck disable=SC2016
printf '#!/bin/sh\n[ "$*" = "--no-install tsc --showConfig" ] && { echo "$TSCONFIG"; exit "${TSC_RC:-0}"; }\necho "$*" >>"$CALLS"\n' >"$work/bin/npx"; chmod +x "$work/bin/npx"
typecheck() { : >"$CALLS"; env PATH="$work/bin:$PATH" "$@" "$root/lib/typecheck.sh" >"$work/log" 2>&1 && cat "$CALLS"; }
if [[ $(typecheck TSCONFIG='{"files": [], "references": [{"path": "./tsconfig.app.json"}]}') == '--no-install tsc --build' ]] \
  && [[ $(typecheck TSCONFIG='{"files": ["./a.ts"]}') == '--no-install tsc --noEmit' && $(typecheck TSCONFIG='error TS18003: No inputs' TSC_RC=2) == '--no-install tsc --noEmit' ]]; then
  pass "typecheck: a list of projects is built, anything else only checked"; else fail "typecheck: $(cat "$work/log" "$CALLS")"; fi

# --- lib/run-script.sh: an optional script of a package.json that can't be read isn't a missing script
mkdir "$work/rs"; script() { (cd "$work/rs" && env -u COMMAND SCRIPT=typecheck OPTIONAL=true "$root/lib/run-script.sh") >"$work/log" 2>&1; }
refused "static-analysis/node in a directory without package.json" 'no readable package.json' script
echo '{"scripts": {},}' >"$work/rs/package.json"; refused "static-analysis/node: a package.json that isn't JSON" 'no readable package.json' script
echo '{"name": "x"}' >"$work/rs/package.json"; if script && grep -q "^::notice::no 'typecheck' script" "$work/log"; then pass "static-analysis/node: no typecheck script"; else fail "run-script: $(cat "$work/log")"; fi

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
refused "lint/docker without a file" 'nothing was linted' hadolint DOCKERFILES=
rm "$work/bin/docker"

# --- deploy/kubernetes
cat >"$work/bin/kubectl" <<'FAKE'
#!/bin/sh
echo "kubectl $*" >>"$CALLS"
[ "$1" != apply ] || echo '{"kind": "Deployment", "metadata": {"name": "web", "namespace": "prod"}, "spec": {"template": {"spec": {"containers": [{"image": "x/web@sha256:'"$(printf '%064d' 1)"'"}]}}}}'
FAKE
chmod +x "$work/bin/kubectl"; echo '{}' >"$work/web.yaml"
k8s() { action deploy/kubernetes "$work" NAMESPACE='' TIMEOUT=60s WAIT=true FIELD_MANAGER=ci MANIFESTS="$1" DIGEST="${2:-}"; }
refused "deploy/kubernetes with empty manifests" 'nothing was applied' k8s $'\n\n'
refused "deploy/kubernetes with no manifests" 'nothing was applied' k8s ''
if k8s web.yaml && grep -q '^kubectl rollout status -n prod Deployment/web' "$CALLS"; then pass "deploy/kubernetes applies and waits"; else fail "kubernetes: $(cat "$work/log")"; fi
if k8s web.yaml "sha256:$(printf '%064d' 1)"; then pass "deploy/kubernetes: with the image asked for"; else fail "kubernetes, digest: $(cat "$work/log")"; fi
refused "deploy/kubernetes: applied without the image asked for" 'nothing that was applied has image digest' k8s web.yaml "sha256:$(printf '%064d' 2)"

# --- a repository can't configure its own scan. The fake docker shows how Trivy and gitleaks are called.
cat >"$work/bin/docker" <<'FAKE'
#!/bin/sh
echo "docker $*" >>"$CALLS"
case "$*" in *"${EMPTY:-nothing}"*) ;; *sarif*) echo '{"runs": [{"results": []}]}' ;; *gitleaks*\ dir\ *) printf '%s\n' "${FILES_JSON:-[]}" ;;
  *--show-suppressed*) printf '%s\n' "${IGNORED:-{\}}" ;; *json*) echo '{}' ;; esac
FAKE
chmod +x "$work/bin/docker"; mkdir "$work/scan"; echo 'scan: {skip-files: [secret.txt]}' >"$work/scan/trivy.yaml"
: >"$CALLS"
scan() { (cd "${DIR:-$work/scan}" && env PATH="$work/bin:$PATH" GITHUB_OUTPUT="$work/out" GITHUB_STEP_SUMMARY="$work/summary" SCAN_PATH=. SCANNERS=vuln,misconfig SEVERITY=HIGH IGNORE_UNFIXED=true HISTORY=false "$@" \
  "$root/vuln-scan/common/scan.sh") >"$work/log" 2>&1; }
if scan && (( $(grep -c 'aquasec/trivy' "$CALLS") == 3 )) \
  && ! grep 'aquasec/trivy' "$CALLS" | grep -v -- '--config /dev/null' >/dev/null && grep -q '^::warning file=trivy.yaml::' "$work/log"; then
  pass "vuln-scan/common: a trivy.yaml is not read, and says so"; else fail "trivy.yaml: $(cat "$work/log" "$CALLS" | tail -8)"; fi

refused "vuln-scan/common: a scanner that leaves no report" 'trivy left no report' scan EMPTY=aquasec/trivy
refused "vuln-scan/common: nor gitleaks" 'gitleaks left no report' scan EMPTY=gitleaks
echo DS-0002 >"$work/scan/.trivyignore"
if scan IGNORED='{"Results": [{"Target": "Dockerfile", "ExperimentalModifiedFindings": [{"Type": "misconfiguration", "Finding": {"ID": "DS-0002", "Severity": "HIGH"}}]},
  {"Target": "package-lock.json", "ExperimentalModifiedFindings": [{"Type": "license", "Finding": {"Name": "GPL-3.0-only", "PkgName": "gpl-dep", "Severity": "HIGH"}}]}]}' \
  && grep -q '^::notice title=Ignored findings::.trivyignore hides 2 finding(s) in .: license GPL-3.0-only (HIGH) in gpl-dep, misconfiguration DS-0002 (HIGH) in Dockerfile$' "$work/log" && grep -qx -- '- misconfiguration DS-0002 (HIGH) in Dockerfile' "$work/summary"; then
  pass "vuln-scan/common: misconfigurations and licences .trivyignore hides are listed"; else fail "trivyignore: $(cat "$work/log")"; fi
if scan IGNORED='{"Results": []}' && ! grep -q 'Ignored findings' "$work/log"; then pass "vuln-scan/common: a .trivyignore that hides nothing"; else fail "trivyignore, nothing: $(cat "$work/log")"; fi
# A secret typed while a merge conflict was resolved: git log shows no diff for it, so the files are scanned too, and a
# line counts when git blames the merge for it. All others the history scan has judged.
hg() { git -C "$work/merged" -c user.name=t -c user.email=t@example.test -c commit.gpgsign=false "$@"; }
git init -q -b main "$work/merged"; mkdir "$work/merged/app"; echo base >"$work/merged/app/f"; echo old >"$work/merged/old"; hg add -A; hg commit -qm base
hg switch -qc side; echo side >"$work/merged/app/f"; hg commit -qam side; hg switch -q main; echo main >"$work/merged/app/f"; hg commit -qam main
hg merge side >/dev/null 2>&1 || true; printf 'both\ntyped here\n' >"$work/merged/app/f"; hg add -A; hg commit -qm merge; m=$(hg rev-parse HEAD)
(echo first; cat "$work/merged/app/f") >"$work/f" && mv "$work/f" "$work/merged/app/f"; hg commit -qam 'a line above'; echo x >"$work/merged/untracked"
secrets='[{"RuleID": "r", "StartLine": 3, "File": "app/f"}, {"RuleID": "r", "StartLine": 1, "File": "app/f"}, {"RuleID": "r", "StartLine": 1, "File": "old"}, {"RuleID": "r", "StartLine": 1, "File": "untracked"}]'
merged() { DIR=$work/merged scan HISTORY=true FILES_JSON="$secrets"; }
if merged; then fail "merge secret: passed"; elif [[ $(grep -c '^leak in the merge commit' "$work/log") == 1 ]] && grep -q "add this line to .gitleaksignore at the repository root: $m:app/f:r:2\$" "$work/log"; then pass "vuln-scan/common: a secret in a merge commit"; else fail "merge secret: $(cat "$work/log")"; fi
echo "$m:app/f:r:2" >"$work/merged/.gitleaksignore"
if merged; then pass "vuln-scan/common: ... accepted by that line, which later edits don't change"; else fail "merge secret accepted: $(cat "$work/log")"; fi
if grep -qE -- '-e GIT_ATTR_SOURCE=4b825dc642cb6eb9a060e54bf8d69288fbee4904 .*gitleaks.* git \.' "$CALLS"; then pass "vuln-scan/common: .gitattributes hides nothing from the history scan"; else fail "attributes: $(grep gitleaks "$CALLS")"; fi

# --- auth/ldap: a DN without a password is an anonymous bind, which servers answer with success
printf '#!/bin/sh\necho "${WHO:-dn:cn=svc}"\n' >"$work/bin/ldapwhoami"; chmod +x "$work/bin/ldapwhoami"
# shellcheck disable=SC2120 # refused passes them
ldap() { action auth/ldap "$work" GITHUB_ENV="$work/env" URL=ldaps://dc.example.test BIND_DN=cn=svc PASSWORD=pw START_TLS=false CA_CERT='' PREFIX=LDAP_ "$@"; }
# shellcheck disable=SC2119
if ldap && [[ $(o whoami) == dn:cn=svc ]]; then pass "auth/ldap: a bind"; else fail "ldap: $(cat "$work/log")"; fi
refused "auth/ldap: no password" 'password is empty' ldap PASSWORD=
refused "auth/ldap: an anonymous session" 'anonymous session' ldap WHO=anonymous

# --- build/ios: the code of pods and the web build gets none of the signing secrets
mkdir -p "$work/ios/App.xcodeproj"; touch "$work/ios/Podfile"
printf '#!/bin/sh\necho Darwin\n' >"$work/bin/uname"; printf '#!/bin/sh\nenv >"$CALLS"; exit 9\n' >"$work/bin/pod"; chmod +x "$work/bin/uname" "$work/bin/pod"
(cd "$work/ios" && env PATH="$work/bin:$PATH" GITHUB_OUTPUT="$work/out" FRAMEWORK=native VERSION=1.2.3 BUILD_NUMBER=7 CERTIFICATE=s3cret-c CERTIFICATE_PASSWORD=s3cret-p PROFILES=s3cret-f API_PRIVATE_KEY=s3cret-k \
  "$root/build/ios/build.sh") >"$work/log" 2>&1 || true
if ! grep -q '^BUILD_NUMBER=7' "$CALLS"; then fail "build/ios did not get to the pods: $(tail -3 "$work/log")"
elif grep -q s3cret "$CALLS"; then fail "pod install sees $(grep s3cret "$CALLS")"; else pass "build/ios: pod install gets no signing secret"; fi
rm "$work/bin/uname" "$work/bin/pod"

# --- lib/mobile.sh: a tool of the project that the project doesn't have
printf '#!/bin/sh\necho "npx $*" >>"$CALLS"\n[ -z "$NO_TOOL" ] || { echo "$NO_TOOL"; exit 1; }\n' >"$work/bin/npx"; mkdir -p "$work/cdv/platforms/android"; touch "$work/cdv/platforms/android/build.gradle"; echo '{}' >"$work/cdv/package.json"
# shellcheck disable=SC2016 # expanded by the inner bash
cordova() { : >"$CALLS"; (cd "$work/cdv" && env PATH="$work/bin:$PATH" NO_TOOL="$1" "$BASH" -euo pipefail -c 'source "$1/lib/common.sh"; source "$1/lib/mobile.sh"; mobile_prepare android cordova ""' _ "$root") >"$work/log" 2>&1; }
if cordova '' && grep -qx 'npx --no-install cordova prepare android' "$CALLS"; then pass "cordova of the project"; else fail "cordova: $(cat "$work/log" "$CALLS")"; fi
refused "cordova that isn't a dependency: what to add" 'npm install --save-dev cordova' cordova 1
mkdir -p "$work/cdv/node_modules/.bin"; touch "$work/cdv/node_modules/.bin/cordova"
refused "cordova that is one, and stops: its own message" 'Could not find installation of TypeScript' cordova 'Could not find installation of TypeScript'
if grep -q 'npm install' "$work/log"; then fail "a tool that is there is called missing: $(cat "$work/log")"; fi
# A file from build-files in a directory that is generated: the project wouldn't be.
rm "$work/cdv/platforms/android/build.gradle"; refused "cordova: platforms/android with no project in it" 'exists but has no android project' cordova ''
mkdir -p "$work/expo/android/app" "$work/expo/ios"; touch "$work/expo/android/app/google-services.json"
# shellcheck disable=SC2016 # expanded by the inner bash
expo() { : >"$CALLS"; (cd "$work/expo" && env PATH="$work/bin:$PATH" NO_TOOL='' "$BASH" -euo pipefail -c 'source "$1/lib/common.sh"; source "$1/lib/mobile.sh"; mobile_prepare "$2" expo ""' _ "$root" "$1") >"$work/log" 2>&1; }
refused "expo: android/ with only google-services.json" 'Put it beside package.json' expo android
refused "expo: ios/ with no project in it" 'exists but has no ios project' expo ios
touch "$work/expo/android/settings.gradle.kts"; mkdir "$work/expo/ios/App.xcodeproj"
if expo android && [[ ! -s $CALLS ]] && expo ios && [[ ! -s $CALLS ]]; then pass "expo: native projects that are committed are used"; else fail "expo: $(cat "$work/log" "$CALLS")"; fi
rm -r "$work/expo/android"; expo android || true
if grep -qx 'npx --no-install expo prebuild --platform android --no-install' "$CALLS"; then pass "expo: generated where there is none"; else fail "expo prebuild: $(cat "$work/log" "$CALLS")"; fi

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
if [[ $got == $'::add-mask::postgres://u:p%2525w@h/db\n::add-mask::postgres://u:p%25w@h/db\n::add-mask::line 2' ]]; then pass "a secret with a % is masked, where the runner decodes the command and where it doesn't (Forgejo)"; else fail "mask: $got"; fi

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
hidden "auth/oidc-exchange: one IdP's own fields" 'connector_id=github%20ci' REPLIES='{"/token": {"access_token": "s3cret-at"}}' TOKEN_URL=https://idp.example.test/token \
  GRANT_TYPE=client-credentials CLIENT_ID=c CLIENT_SECRET=s3cret-cs CLIENT_AUTH=secret-post EXTRA_FIELDS=$'\nconnector_id=github ci\n' "$root/auth/oidc-exchange/exchange.sh"
exchange() { env PATH="$work/bin:$PATH" GITHUB_ENV="$work/env" GITHUB_OUTPUT="$work/out" TOKEN_URL=https://idp.example.test/token GRANT_TYPE=client-credentials CLIENT_ID=c EXTRA_FIELDS="$1" "$root/auth/oidc-exchange/exchange.sh" >"$work/log" 2>&1; }
refused "auth/oidc-exchange: an extra field that has an input" 'grant_type has an input of its own' exchange grant_type=password
refused "auth/oidc-exchange: an extra field without a value" 'each line must be name=value' exchange connector_id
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

# AKS with Entra ID: kubectl runs kubelogin for it, which GitHub's images lack, so it is installed; not for other clusters
printf '#!/bin/sh\nwhile [ "$1" != --file ]; do shift; done; echo "$KUBECONF" >"$2"\n' >"$work/bin/az"; printf '#!/bin/sh\necho "kubelogin $*" >>"$CALLS"\n' >"$work/fake-kubelogin"; chmod +x "$work/bin/az" "$work/fake-kubelogin"
aks() { : >"$CALLS"; rm -f "$RUNNER_TEMP/ci-steps/bin/kubelogin"; (cd "$work" && env PATH="$work/bin:$PATH" GITHUB_ENV="$work/env" GITHUB_OUTPUT="$work/out" GITHUB_PATH="$work/path" METHOD=aks CLUSTER=c RESOURCE_GROUP=g NAMESPACE='' KUBECONF="$1" \
  CI_STEPS_CACHE="$work/toolcache" "$root/auth/kubernetes/kubernetes.sh") >"$work/log" 2>&1; }
if aks 'users: []' && ! grep -q '^kubelogin' "$CALLS"; then pass "auth/kubernetes: AKS with local accounts needs no kubelogin"; else fail "aks: $(cat "$work/log")"; fi
cp "$work/fake-kubelogin" "$work/bin/kubelogin"
if aks "$(printf 'users:\n- name: u\n  user:\n    exec:\n      command: kubelogin\n')" && grep -qx 'kubelogin convert-kubeconfig -l azurecli' "$CALLS"; then pass "auth/kubernetes: AKS with Entra ID uses the az session"; else fail "aks, entra: $(cat "$work/log")"; fi
rm "$work/bin/kubelogin" "$work/bin/az"

# --- a release that stopped after publishing is run again: the same gem or crate is no error, another one is
rubygem() { # VAR=value...: push the gem that holds {"gem":1}
  printf '{"gem":1}' >"$work/app-1.2.3.gem"
  action release/gem "$work" VERSION=1.2.3 TOKEN=s3cret-gem HOST=https://gems.example.test/acme DRY_RUN=false PREBUILT="$work/app-1.2.3.gem" ROLE='' VERSION_FILE='' NAME='' GITHUB_STEP_SUMMARY="$work/summary" "$@"
}
printf '#!/bin/sh\necho "gem $*" >>"$CALLS"\n[ "$1" != push ] || [ -z "$PUSH_FAILS" ] || { echo "Repushing of gem versions is not allowed." >&2; exit 1; }\n' >"$work/bin/gem"; chmod +x "$work/bin/gem"
: >"$SENT"
if rubygem PUSH_FAILS='' && grep -q '^gem push --host https://gems.example.test/acme ' "$CALLS"; then pass "release/gem: to another host"; else fail "gem: $(cat "$work/log" "$CALLS")"; fi
if rubygem PUSH_FAILS=1 REPLIES='{"/acme/gems/app-1.2.3.gem": {"gem": 1}}' && grep -q '^::notice::app-1.2.3.gem is on https://gems.example.test/acme already' "$work/log" && grep -qx 'Authorization: s3cret-gem' "$SENT" && ! grep -q s3cret "$CALLS"; then
  pass "release/gem: a re-run"; else fail "gem re-run: $(cat "$work/log" "$CALLS")"; fi
refused "release/gem: another gem with this version" 'with other contents' rubygem PUSH_FAILS=1 REPLIES='{"/acme/gems/app-1.2.3.gem": {"gem": 2}}'
# A gem built by another job: its metadata names it.
mkdir -p "$work/gm/lib" && printf -- '--- !ruby/object:Gem::Specification\nname: other\nversion: 1.2.3\n' | gzip >"$work/gm/metadata.gz" && tar -cf "$work/other-1.2.3.gem" -C "$work/gm" metadata.gz
if rubygem PUSH_FAILS='' PREBUILT="$work/other-1.2.3.gem" NAME=other && grep -q '^gem push' "$CALLS"; then pass "release/gem: the gem asked for"; else fail "gem name: $(cat "$work/log")"; fi
refused "release/gem: another gem from the package job" "is the gem 'other', not app: nothing was pushed" rubygem PUSH_FAILS='' PREBUILT="$work/other-1.2.3.gem" NAME=app
# The version constant: VERSION, in any place a gem has it, and no other.
mkdir -p "$work/gem/lib/app"; touch "$work/gem/app.gemspec"
printf '#!/bin/sh\nenv >"$CALLS"; touch app-1.2.3.gem; echo "  File: ${BUILT:-app-1.2.3.gem}"; touch "${BUILT:-app-1.2.3.gem}"\n' >"$work/bin/gem"
# shellcheck disable=SC2120 # refused passes them
build() { printf '%s\n' 'module App' '  API_VERSION = "7"' '  VERSION = "0.1.0".freeze' '  MIN_VERSION="3"' 'end' >"$work/gem/lib/app/version.rb"
  action release/gem "$work/gem" VERSION=1.2.3 TOKEN=s3cret-gem HOST=https://rubygems.org DRY_RUN=true PREBUILT='' NAME='' ROLE=r VERSION_FILE='' ACTIONS_ID_TOKEN_REQUEST_TOKEN=s3cret-oidc GITHUB_STEP_SUMMARY="$work/summary" "$@"; }
# shellcheck disable=SC2119
if build && [[ $(sed -n '2,4p' "$work/gem/lib/app/version.rb" | tr -d '\n') == '  API_VERSION = "7"  VERSION = "1.2.3".freeze  MIN_VERSION="3"' ]]; then pass "release/gem: only VERSION is set"; else fail "gem version: $(cat "$work/log" "$work/gem/lib/app/version.rb")"; fi
if grep -q s3cret "$CALLS"; then fail "gem build sees $(grep s3cret "$CALLS")"; else pass "release/gem: the gemspec gets no token"; fi
one() { build VERSION_FILE=lib/app/other.rb; }
printf 'module App\n  GEM_VERSION = "0.1.0"\nend\n' >"$work/gem/lib/app/other.rb"
if one && grep -qx '  GEM_VERSION = "1.2.3"' "$work/gem/lib/app/other.rb"; then pass "release/gem: GEM_VERSION, when it is the only one"; else fail "GEM_VERSION: $(cat "$work/log" "$work/gem/lib/app/other.rb")"; fi
printf 'API_VERSION = "7"\nMIN_VERSION = "3"\n' >"$work/gem/lib/app/other.rb"; refused "release/gem: two constants, and neither is VERSION" 'no VERSION = "..."' one; rm "$work/gem/lib/app/other.rb"
refused "release/gem: a gemspec with a version of its own" 'app-0.9.0.gem is not version 1.2.3' build BUILT=app-0.9.0.gem

# --- steps of the standard pipelines, and later steps of actions. step FILE LINE: the script of the step that has LINE.
step() { awk -v l="$2" '!on && index($0, l) { on = 1; next } on == 1 && /^ *run: \|/ { on = 2; next } on == 2 && !d { match($0, /^ */); d = RLENGTH }
  on == 2 && /[^ ]/ { match($0, /^ */); if (RLENGTH < d) exit } on == 2 { print substr($0, d + 1) }' "$root/$1" >"$work/step.sh"; [[ -s $work/step.sh ]] || fail "$1: no step '$2'"; }
step release/crate/action.yml 'CRATE: ${{'
export TARGET=$work/target; mkdir -p "$TARGET/package"; echo crate >"$TARGET/package/fixture-1.2.3.crate"
sum=$(if command -v sha256sum >/dev/null; then sha256sum "$TARGET/package/fixture-1.2.3.crate"; else shasum -a 256 "$TARGET/package/fixture-1.2.3.crate"; fi | cut -d' ' -f1)
cargopub() { : >"$CALLS"; (cd "$work/crate" && env PATH="$work/bin:$PATH" GITHUB_ACTION_PATH="$root/release/crate" PACKAGE='' DRY_RUN=false TOKEN=s3cret-crate INDEX='' CRATE=fixture@1.2.3 "$@" "$BASH" -e -o pipefail "$work/step.sh") >"$work/log" 2>&1; }
if cargopub && grep -qx 'cargo publish --allow-dirty --no-verify' "$CALLS" && grep -qx 'CARGO_REGISTRY_TOKEN=s3cret-crate' "$CALLS"; then pass "release/crate: to crates.io"; else fail "crate: $(cat "$work/log" "$CALLS")"; fi
private=sparse+https://cargo.example.test/index/
if cargopub INDEX=$private && grep -qx 'cargo publish --allow-dirty --no-verify --registry ci-steps' "$CALLS" && grep -qx "CARGO_REGISTRIES_CI_STEPS_INDEX=$private" "$CALLS" \
  && grep -qx 'CARGO_REGISTRIES_CI_STEPS_TOKEN=s3cret-crate' "$CALLS" && ! grep -q '^CARGO_REGISTRY_TOKEN' "$CALLS"; then pass "release/crate: to another registry, with its token only"; else fail "crate registry: $(cat "$work/log" "$CALLS")"; fi
if cargopub INDEX=$private PUBLISH_TO='["acme-crates"]' && grep -q -- '--registry acme-crates$' "$CALLS" && grep -qx "CARGO_REGISTRIES_ACME_CRATES_INDEX=$private" "$CALLS" && grep -qx 'CARGO_REGISTRIES_ACME_CRATES_TOKEN=s3cret-crate' "$CALLS"; then
  pass "release/crate: under the name package.publish has"; else fail "crate publish list: $(cat "$work/log" "$CALLS")"; fi
refused "release/crate: package.publish with several names" 'names several registries (a b)' cargopub INDEX=$private PUBLISH_TO='["a", "b"]'
if cargopub INDEX=$private TOKEN='' DRY_RUN=true && ! grep -q '^cargo publish' "$CALLS"; then pass "release/crate: a dry run without the token doesn't ask the registry"; else fail "crate dry run: $(cat "$work/log" "$CALLS")"; fi
refused "release/crate: another registry without a token" "needs the registry's token" cargopub INDEX=$private TOKEN=
refused "release/crate: an index that isn't https" 'must be an https://' cargopub INDEX=http://cargo.example.test/index/
if cargopub PUBLISH_RC=101 REPLIES="{\"index.crates.io/fi/xt/fixture\": {\"vers\": \"1.2.3\", \"cksum\": \"$sum\"}}" && grep -q '^::notice::fixture@1.2.3 is in the registry already' "$work/log"; then pass "release/crate: a re-run"; else fail "crate re-run: $(cat "$work/log")"; fi
: >"$SENT"; if cargopub INDEX=$private PUBLISH_RC=101 REPLIES="{\"/index/fi/xt/fixture\": {\"vers\": \"1.2.3\", \"cksum\": \"$sum\"}}" && grep -qx 'Authorization: s3cret-crate' "$SENT"; then pass "release/crate: a re-run, another registry"; else fail "crate re-run, registry: $(cat "$work/log")"; fi
refused "release/crate: another crate with this version" 'with other contents' cargopub PUBLISH_RC=101 REPLIES='{"/fi/xt/fixture": {"vers": "1.2.3", "cksum": "00"}}'
if cargopub PUBLISH_RC=101 REPLIES='{"/fi/xt/fixture": {"vers": "1.2.2", "cksum": "00"}}'; then fail "crate: a failed publish passed"; else pass "release/crate: any other failure"; fi
# go.yml: GoReleaser's tag, on this run's commit
cat >"$work/bin/gh" <<'FAKE'
#!/bin/sh
echo "gh $*" >>"$CALLS"
case "$*" in *commits/tags/*) [ -n "$TAGGED" ] || exit 1; echo "$TAGGED" ;; *releases\?per_page*) echo "${RELEASED:-false}"; [ "$RELEASED" != unknown ] ;; *git/refs\ -f*) [ -z "$FORBID" ] ;; esac
FAKE
chmod +x "$work/bin/gh"; git init -q "$work/gorepo"
git -C "$work/gorepo" -c user.name=t -c user.email=t@example.test commit -q --allow-empty -m x; sha=$(git -C "$work/gorepo" rev-parse HEAD)
step .github/workflows/go.yml 'name: tag this commit'
gotag() { : >"$CALLS"; : >"$work/out"; (cd "$work/gorepo" && env PATH="$work/bin:$PATH" TAG=v1.2.3 GITHUB_OUTPUT="$work/out" GITHUB_REPOSITORY=acme/app GITHUB_SHA="$sha" "$@" "$BASH" -e -o pipefail "$work/step.sh") >"$work/log" 2>&1; }
create="gh api repos/acme/app/git/refs -f ref=refs/tags/v1.2.3 -f sha=$sha"
if gotag TAGGED='' DRY_RUN=false && grep -qF "$create" "$CALLS" && [[ $(git -C "$work/gorepo" rev-parse v1.2.3) == "$sha" ]]; then
  [[ $(o created) == true ]] && pass "go.yml creates the tag on GitHub, on this commit, and says so for the step that takes it back"; else fail "go tag: $(cat "$work/log" "$CALLS")"; fi
if gotag TAGGED="$sha" DRY_RUN=false && ! grep -q git/refs "$CALLS" && [[ -z $(o created) ]]; then pass "go.yml: the tag is there already"; else fail "go tag exists: $(cat "$work/log" "$CALLS")"; fi
refused "go.yml: the tag is another commit's" 'this commit was not released' gotag TAGGED="$(printf '%040d' 7)" DRY_RUN=false
if gotag TAGGED='' DRY_RUN=true && [[ ! -s $CALLS ]]; then pass "go.yml: a dry run asks GitHub for nothing"; else fail "go tag dry run: $(cat "$CALLS")"; fi
refused "go.yml: the job token may not create it: what to do" 'push the tag yourself (git tag v1.2.3' gotag TAGGED='' DRY_RUN=false FORBID=1
step .github/workflows/go.yml "- if: (failure() || cancelled()) && steps.tag.outputs.created == 'true'"
if gotag && grep -qx 'gh api -X DELETE repos/acme/app/git/refs/tags/v1.2.3' "$CALLS" && gotag RELEASED=true && ! grep -q DELETE "$CALLS" && gotag RELEASED=unknown && ! grep -q DELETE "$CALLS"; then
  pass "go.yml: a tag without a release, or a draft, is taken back"; else fail "go untag: $(cat "$work/log" "$CALLS")"; fi
# rescan.yml: which release's image
step .github/workflows/rescan.yml 'id: ref'
rescan() { # TAG-PREFIX, the latest release, the list
  : >"$work/out"; : >"$CALLS"
  env PATH="$work/bin:$PATH" IMAGE=ghcr.io/acme/api TAG='' PREFIX="$1" USERNAME='' GH_TOKEN=t API=https://api.example.test REPO=acme/app GITHUB_OUTPUT="$work/out" \
    REPLIES="{\"/latest\": $2, \"per_page=100\": $3}" "$BASH" -e -o pipefail "$work/step.sh" >"$work/log" 2>&1
}
if rescan v '{"tag_name": "v3.1.0"}' '[]' && [[ $(o image) == ghcr.io/acme/api:3.1.0 && $(o name) == -ghcr.io-acme-api-3.1.0 ]]; then pass "rescan.yml: the latest release"; else fail "rescan: $(cat "$work/log" "$work/out")"; fi
if rescan api/v '{"tag_name": "web/v3.1.0"}' '[{"tag_name": "web/v3.1.0"}, {"tag_name": "api/v2.1.0-rc.1", "prerelease": true}, {"tag_name": "api/v2.0.0"}]' && [[ $(o image) == ghcr.io/acme/api:2.0.0 ]]; then
  pass "rescan.yml in a monorepo: this project's newest release"; else fail "rescan monorepo: $(cat "$work/log" "$work/out")"; fi
refused "rescan.yml: another project's releases only" 'no GitHub release api/vX.Y.Z' rescan api/v '{"tag_name": "web/v3.1.0"}' '[{"tag_name": "web/v3.1.0"}]'

# mobile-release.yml: each store has the names it needs before anything is released
step .github/workflows/mobile-release.yml 'name: check inputs'
stores() { env STORES="$1" PACKAGE_NAME="$2" APPGALLERY_PACKAGE_NAME="$3" BUNDLE_ID="$4" "$BASH" -e -o pipefail "$work/step.sh" >"$work/log" 2>&1; }
if stores 'google-play, appgallery' com.acme.app com.acme.app.huawei '' && stores appgallery '' com.acme.app.huawei '' && stores app-store '' '' com.acme.app; then
  pass "mobile-release.yml: a package name for each store"; else fail "mobile-release stores: $(cat "$work/log")"; fi
refused "mobile-release.yml: Google Play without its package name" 'store google-play needs package-name' stores google-play '' com.acme.app.huawei ''
refused "mobile-release.yml: AppGallery without one" 'store appgallery needs package-name' stores appgallery '' '' ''
refused "mobile-release.yml: no store" 'stores is empty' stores ' , ' com.acme.app '' ''
# ... and AppGallery gets the build of CD's run on main, not of a pull request with the same head commit
step .github/workflows/mobile-release.yml '- id: run'
cat >"$work/bin/gh" <<'FAKE'
#!/usr/bin/env bash
case "$*" in *actions/artifacts*) printf '%s\n' 333 222 111 ;; *actions/runs/*) for a; do case $a in repos/*) id=${a##*/} ;; esac; f=$a; done; "$REAL_JQ" -r --arg id "$id" ".[\$id] | $f" <<<"$RUNS" ;; esac
FAKE
chmod +x "$work/bin/gh"
own='"head_repository": {"full_name": "o/r"}, "repository": {"full_name": "o/r"}'
picks() { : >"$work/out"; env PATH="$work/bin:$PATH" REAL_JQ="$real_jq" RUNS="{\"333\": {\"event\": \"pull_request\", \"head_branch\": \"main\", $own}, \"222\": {\"event\": \"push\", \"head_branch\": \"other\", $own}, \"111\": {\"event\": \"push\", \"head_branch\": \"$1\", $own}}" \
  REPO=o/r COMMIT=c REF=refs/heads/main GITHUB_OUTPUT="$work/out" "$BASH" -e "$work/step.sh" >"$work/log" 2>&1; }
if picks main && [[ $(o id) == 111 ]]; then pass "mobile-release.yml: CD's own run"; else fail "run: $(cat "$work/log" "$work/out")"; fi
refused "mobile-release.yml: no run of CD" 'no android-signed artifact' picks feature
# setup/dotnet: several SDKs, one per line for actions/setup-dotnet; global.json only without them
mkdir -p "$work/net"; echo '{}' >"$work/net/global.json"
net() { action setup/dotnet "$work/net" VERSION="$1"; }
lines() { awk '/^version<</ { on = 1; next } /^CI_STEPS_END$/ { on = 0 } on' "$work/out" | tr '\n' ' '; }
if net ' 9.0.x, 10.0.x
11.0.100-rc.1 ' && [[ $(lines) == '9.0.x 10.0.x 11.0.100-rc.1 ' ]] && ! grep -q '^global-json=' "$work/out"; then pass "setup/dotnet: several SDKs"; else fail "setup/dotnet: $(cat "$work/out" "$work/log")"; fi
if net '' && grep -q '^global-json=.*/net/global.json$' "$work/out" && [[ -z $(lines) ]] && rm "$work/net/global.json" && net '' && [[ $(lines) == '10.0.x ' ]]; then pass "setup/dotnet: global.json, else the default"; else fail "setup/dotnet default: $(cat "$work/out" "$work/log")"; fi
refused "setup/dotnet: not a version" 'is not a version' net '9.0.x $(id)'

# node.yml: npm pack doesn't run prepublishOnly. What counts is whether the tarball has the files package.json names.
step .github/workflows/node.yml 'name: pack'
cat >"$work/bin/npm" <<'FAKE'
#!/bin/sh
[ "$1" = pack ] || exit 0
mkdir -p "$3" "$WORK/pk/package"; cp package.json "$WORK/pk/package/"; for f in $HAS; do mkdir -p "$WORK/pk/package/$(dirname "$f")"; : >"$WORK/pk/package/$f"; done; tar -czf "$3/x-1.2.3.tgz" -C "$WORK/pk" package
FAKE
chmod +x "$work/bin/npm"; mkdir -p "$work/npmpkg"
packs() { # the files in the package, package.json
  rm -rf "$work/pk" "$RUNNER_TEMP/dist"; echo "$2" >"$work/npmpkg/package.json"; (cd "$work/npmpkg" && env PATH="$work/bin:$PATH" WORK="$work" HAS="$1" VERSION=1.2.3 "$BASH" -e -o pipefail "$work/step.sh") >"$work/log" 2>&1; }
built='"main": "./dist/index", "types": "dist/index.d.ts", "bin": {"x": "bin/x.js"}, "exports": {".": {"import": "./dist/index.mjs"}, "./*": "./dist/*.js"}'
refused "node.yml: a package built in prepublishOnly, next to prepare: husky" 'the package lacks dist/index dist/index.mjs dist/index.d.ts, which package.json points to' packs bin/x.js "{$built, \"scripts\": {\"prepublishOnly\": \"npm run build\", \"prepare\": \"husky\"}}"
if packs 'bin/x.js dist/index.js dist/index.d.ts dist/index.mjs' "{$built, \"scripts\": {\"prepublishOnly\": \"npm test\"}}" && grep -q "::notice::prepublishOnly isn't run" "$work/log" \
  && packs index.js '{"scripts": {"prepublishOnly": "npm test"}}' && packs '' "{$built}" && packs '' '{"scripts": {"prepack": "x"}, "main": "x.js"}'; then pass "node.yml: a package with its files, or without prepublishOnly"; else fail "pack: $(cat "$work/log")"; fi
rm "$work/bin/npm"
# The names the release job may publish, read from the repository by the version job.
step .github/workflows/ruby.yml '- id: name'
gemname() { rm -rf "$work/gs"; mkdir "$work/gs"; printf '%s\n' "$1" >"$work/gs/a.gemspec"; : >"$work/out"; (cd "$work/gs" && GITHUB_OUTPUT=$work/out "$BASH" -e "$work/step.sh" >"$work/log" 2>&1) && o name; }
if [[ $(gemname '  spec.name          = "acme-api"') == acme-api && $(gemname "  s.name = 'acme_api'.freeze") == acme_api && $(gemname '  spec.name = NAME') == '' && $(gemname '  # spec.name = "old"') == '' ]]; then
  pass "ruby.yml: the gem's name from its gemspec"; else fail "gem name: $(cat "$work/log")"; fi
step .github/workflows/dotnet.yml '- id: name'
ids() { : >"$work/out"; (cd "$work/sln" && GITHUB_OUTPUT=$work/out "$BASH" -e -o pipefail "$work/step.sh" >"$work/log" 2>&1) && o name; }
mkdir -p "$work/sln/src" "$work/sln/obj"; echo '<Project><PropertyGroup><PackageId>Acme.Api.Client</PackageId></PropertyGroup></Project>' >"$work/sln/src/Client.csproj"; echo '<Project/>' >"$work/sln/src/Acme.Core.fsproj"; echo '<id>Nope</id>' >"$work/sln/obj/x.nuspec"
one=$(ids); echo '<Project><PropertyGroup><PackageId>Acme.$(MSBuildProjectName)</PackageId></PropertyGroup></Project>' >"$work/sln/Directory.Build.props"
if [[ $one == 'Acme.Api.Client Acme.Core Client ' && " $(ids)" == *' Acme.* '* ]]; then pass "dotnet.yml: the package IDs of the projects"; else fail "ids: '$one' '$(ids)' $(cat "$work/log")"; fi
# docker.yml: CD that runs again on a commit released since leaves the release's image tags alone
step .github/workflows/docker.yml '- id: released'
git init -q "$work/cdrepo"; git -C "$work/cdrepo" -c user.name=t -c user.email=t@example.test commit -q --allow-empty -m x
released() { : >"$work/out"; (cd "$work/cdrepo" && SEMVER=$1 GITHUB_OUTPUT=$work/out "$BASH" -e -o pipefail "$work/step.sh" >"$work/log" 2>&1) && o released; }
a=$(released 1.4.0); for t in v11.4.0 v1.4.0-1; do git -C "$work/cdrepo" tag $t; done; b=$(released 1.4.0); git -C "$work/cdrepo" tag api/v1.4.0
if [[ $a == '' && $b == '' && $(released 1.4.0) == true && $(released 1.4.1) == '' ]]; then pass "docker.yml: a commit released since"; else fail "released: '$a' '$b' $(cat "$work/log")"; fi
meta() { action release/docker "$work/cdrepo" IMAGE=ghcr.io/acme/api VERSION=1.4.0 LATEST=auto IMMUTABLE=false SHA=0123456789 SOURCE=x VERSION_TAGS="$1"; grep -oE '^ghcr.io/acme/api:.*' "$work/out" | sed 's/.*://; s/^tree-.*/tree/' | tr '\n' ' '; }
if [[ $(meta true) == '1.4.0 1.4 1 latest sha-0123456 tree ' && $(meta false) == 'sha-0123456 tree ' ]]; then pass "release/docker: version-tags false pushes sha-* and tree-* only"; else fail "tags: $(meta true) / $(meta false)"; fi
order=$(grep -oE 'cosign sign --yes|imagetools create' "$root/release/docker/action.yml" | tr '\n' ',')
if [[ $order == 'cosign sign --yes,imagetools create,' ]]; then pass "release/docker: signs before it tags"; else fail "release/docker order: $order"; fi
# the artifact's name of a project in a directory
step .github/workflows/node.yml "id: names"
names() { : >"$work/out"; env DIR="$1" GITHUB_OUTPUT="$work/out" "$BASH" -e -o pipefail "$work/step.sh" && o suffix; }
if [[ $(names .) == '' && $(names ./) == '' && $(names services/api) == -services-api && $(names './my app/') == -my-app ]]; then pass "node.yml: an artifact name per project"; else fail "names: $(names .) $(names ./) $(names services/api) $(names './my app/')"; fi
step .github/workflows/docker.yml "id: names"
names() { : >"$work/out"; env CONTEXT="$1" FILE="$2" NAME="${3:-}" GITHUB_OUTPUT="$work/out" "$BASH" -e -o pipefail "$work/step.sh" && o suffix; }
if [[ $(names . '') == '' && $(names services/api '') == -services-api && $(names . web/Dockerfile) == -web-Dockerfile && $(names . '' web) == -web ]]; then pass "docker.yml: an artifact name per image"; else fail "names: $(names . '') $(names . web/Dockerfile)"; fi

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

# --- test/outdated.sh: a newer version counts once it has been out long enough, and an unreadable list is no "ok"
mkdir "$work/rel"
ago() { jq -nr --argjson d "$1" 'now - $d * 86400 | floor | todate'; }
for r in $(awk '$1 == "tool" && $4 ~ /github\.com/ { split($4, p, "/"); print p[4] "_" p[5] }' "$root/lib/tools.txt") kubernetes_kubernetes hashicorp_terraform \
  aquasecurity_trivy gitleaks_gitleaks zizmorcore_zizmor rhysd_actionlint hadolint_hadolint goodwithtech_dockle koalaman_shellcheck moby_buildkit; do
  echo "[{\"tag_name\": \"v0.0.1\", \"draft\": false, \"prerelease\": false, \"published_at\": \"$(ago 400)\"}]" >"$work/rel/$r.json"
done
outdated() { env CI_STEPS_RELEASES="$work/rel" "$BASH" "$root/test/outdated.sh" >"$work/log" 2>&1; }
if outdated; then pass "outdated.sh: all pins current"; else fail "outdated.sh: $(cat "$work/log")"; fi
release() { jq -n --arg t "$1" --arg d "$(ago "$2")" --argjson p "$3" --arg old "$(ago 400)" '[{tag_name: $t, draft: false, prerelease: $p, published_at: $d},
  {tag_name: "v0.0.1", draft: false, prerelease: false, published_at: $old}]' >"$work/rel/sigstore_cosign.json"; }
release v99.0.0 5 false; if outdated; then pass "outdated.sh: a release of five days doesn't count"; else fail "outdated.sh, young: $(cat "$work/log")"; fi
release v99.0.0 90 true; if outdated; then pass "outdated.sh: nor does a pre-release"; else fail "outdated.sh, pre-release: $(cat "$work/log")"; fi
release v99.0.0 40 false; refused "outdated.sh: a tool that is behind" 'OLD: cosign' outdated
echo '{"message": "rate limit"}' >"$work/rel/sigstore_cosign.json"; refused "outdated.sh: an answer that is no list" 'FAIL: cosign' outdated

if (( fails )); then echo "$fails check(s) failed"; exit 1; fi
echo "all guard checks passed"
