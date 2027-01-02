#!/usr/bin/env bash
# auth/dependencies and its cleanup: variables (job and image build), files inside the project only, the SSH key
# handed to auth/ssh, and no value in the log. Usage: test/dependencies.sh
# shellcheck disable=SC2015,SC1078,SC1079 # "check && ok || bad": ok and bad always succeed, so only one of them runs; values of several lines
set -euo pipefail
cd "$(dirname "$0")/.."
root=$PWD t=$(mktemp -d) n=0 checks=0 f=none
trap 'rm -rf "$t"' EXIT
ok() { checks=$((checks + 1)); echo "✓ $1"; }
bad() { checks=$((checks + 1)); n=$((n + 1)); echo "✗ $1"; sed 's/^/    /' "$t/job/log"; }
new_job() { rm -rf "$t/job" && mkdir -p "$t/job/home" "$t/job/rt" "$t/job/app/android" && : >"$t/job/env" && : >"$t/job/out"; }
run() {
  local script=$1; shift
  (cd "$t/job" && env -i PATH="$PATH" HOME="$t/job/home" CI_STEPS_PW_HOME="$t/job/home" RUNNER_TEMP="$t/job/rt" GITHUB_ENV="$t/job/env" \
    GITHUB_OUTPUT="$t/job/out" GITHUB_RUN_ID=7 GITHUB_API_URL=https://127.0.0.1:9 "$@" "$BASH" "$root/$script") >"$t/job/log" 2>&1
}
deps() { run auth/dependencies/dependencies.sh "$@"; }
# silent SECRET: it is in the log only to be masked
silent() { grep -qF -- "::add-mask::$1" "$t/job/log" && [[ $(grep -v '^::add-mask::' "$t/job/log") != *"$1"* ]]; }
b64() { printf '%s' "$1" | base64 | tr -d '\n'; }
# a made-up token, put together here so that no scanner takes it for a real one
tok=read_only_$(printf 'a1B2%.0s' 1 2 3 4 5 6)

new_job
deps && [[ ! -s $t/job/env && ! -s $t/job/out ]] && ok "nothing given: nothing done" || bad "nothing given"

new_job
deps DEPENDENCIES_ENV="# a comment
NPM_TOKEN=$tok

NuGetPackageSourceCredentials_acme=Username=ci;Password=${tok}x"$'\r' \
  && grep -qx "$tok" "$t/job/env" && grep -qx "NuGetPackageSourceCredentials_acme=*<<.*" "$t/job/env" \
  && grep -qx "Username=ci;Password=${tok}x" "$t/job/env" && silent "$tok" && silent "${tok}x" && [[ ! -s $t/job/out ]] \
  && ok "variables are exported, and masked, also the token inside a value" || bad "variables"
run auth/cleanup/cleanup.sh && grep -qx 'NPM_TOKEN=' "$t/job/env" && ok "cleanup blanks them" || bad "cleanup: variables"

# What is no secret stays readable: with "acme" masked, the runner would drop the job output com.acme.shop.
new_job
deps DEPENDENCIES_ENV="ORG_GRADLE_PROJECT_gprUser=acme
CARGO_NET_GIT_FETCH_WITH_CLI=true
GOPRIVATE=github.com/acme/*
BUNDLE_GEMS__EXAMPLE__COM=ci-bot:Sh0rt!pass
NuGetPackageSourceCredentials_acme=Username=ci;Password=0ther!pass
GOPROXY=https://ci:g0proxy-pw@proxy.example.com,direct" \
  && ! grep -qE '^::add-mask::(acme|true|github.com/acme/\*|ci)?$' "$t/job/log" && grep -qx acme "$t/job/env" \
  && grep -qx '::add-mask::Sh0rt!pass' "$t/job/log" && grep -qx '::add-mask::0ther!pass' "$t/job/log" && grep -qx '::add-mask::g0proxy-pw' "$t/job/log" \
  && ok "user names, true and Go's module patterns aren't masked; a short password inside a value is" || bad "masks"
# The names and values next to those are secrets.
new_job
deps DEPENDENCIES_ENV="GOOGLE_MAPS_API_KEY=AIza-short
GORELEASER_KEY=gr-short
REGISTRY_PASSWORD=8675309
NEXUS_USER=ci:n3xus-pw
PROXY_USER=$tok-as-a-user-name" \
  && for v in AIza-short gr-short 8675309 ci:n3xus-pw n3xus-pw "$tok-as-a-user-name"; do grep -qxF "::add-mask::$v" "$t/job/log" || { bad "not masked: $v"; break; }; done \
  && ok "GOOGLE_ and GORELEASER_ names, long numbers and a user name that holds a token are masked"
# Long names in a URL without credentials and in Username= are no tokens; a token in the URL's path is one.
new_job
deps DEPENDENCIES_ENV="NPM_CONFIG_REGISTRY=https://nexus.example.com/repository/acme-engineering-platform/
NuGetPackageSourceCredentials_acme=Username=acme-engineering-platform;Password=0ther!pass
PIP_INDEX_URL=https://pypi.example.com/$tok/acme/" \
  && ! grep -qxF '::add-mask::acme-engineering-platform' "$t/job/log" && grep -qx '::add-mask::0ther!pass' "$t/job/log" && grep -qxF "::add-mask::$tok" "$t/job/log" \
  && ok "a long name in a plain URL or Username= isn't masked; a token in a URL's path is" || bad "names in URLs: $(grep add-mask "$t/job/log")"
new_job
deps DEPENDENCIES_ENV="GOPRIVATE=github.com/acme/*"
run auth/cleanup/cleanup.sh && grep -qx 'GOPRIVATE=' "$t/job/env" && ok "cleanup blanks those too" || bad "cleanup: plain variables"

new_job
deps DOCKER_BUILD=true DEPENDENCIES_ENV="NPM_TOKEN=$tok" && [[ ! -s $t/job/env ]] && silent "$tok" \
  && f=$(sed -n 's/^NPM_TOKEN=//p' "$t/job/out") && [[ $(cat "$f") == "$tok" && -n $(find "$f" -perm 600) ]] \
  && ok "docker-build: a file for a BuildKit secret, no variable" || bad "docker-build"
run auth/cleanup/cleanup.sh && [[ ! -e $f ]] && ok "cleanup removes it" || bad "cleanup: BuildKit secret"

new_job
! deps DEPENDENCIES_ENV="NPM_TOKEN=ok
$tok" && grep -q "entry 2 isn't NAME=value" "$t/job/log" && ! grep -qF "$tok" "$t/job/log" \
  && ok "a line without a name is refused, and not shown" || bad "a bad line"
new_job
! deps DEPENDENCIES_ENV="ORG_GRADLE_PROJECT_gpr.key=$tok" && grep -q 'letters, digits and _ only' "$t/job/log" && ! grep -qF "$tok" "$t/job/log" && ok "a name with a dot: what a name may have" || bad "gpr.key"
new_job
! deps DEPENDENCIES_ENV='NODE_OPTIONS=--require /tmp/x' && grep -q reserved "$t/job/log" && ok "a variable of the runner is refused" || bad "NODE_OPTIONS"

new_job
deps WORKDIR=app FILES=".env=$(b64 'API_URL=https://api.example.com')
android/app/google-services.json=$(b64 '{"project_info": {}}')" \
  && [[ $(cat "$t/job/app/.env") == API_URL=https://api.example.com && $(cat "$t/job/app/android/app/google-services.json") == '{"project_info": {}}' ]] \
  && ok "files are written below working-directory" || bad "files"
run auth/cleanup/cleanup.sh && [[ ! -e $t/job/app/.env && ! -e $t/job/app/android/app/google-services.json && -d $t/job/app/android ]] \
  && ok "cleanup removes them" || bad "cleanup: files"

new_job
deps WORKDIR=app FILES="ios/My App/GoogleService-Info.plist=$(b64 '<plist/>')" && [[ $(cat "$t/job/app/ios/My App/GoogleService-Info.plist") == '<plist/>' ]] \
  && run auth/cleanup/cleanup.sh && [[ ! -e "$t/job/app/ios/My App/GoogleService-Info.plist" ]] && ok "a path with a space, and its cleanup" || bad "a path with a space"
new_job
! deps WORKDIR=app FILES="a\$b=$(b64 x)" && grep -q 'path of entry 1 has a character' "$t/job/log" && ok "another character in a path: the path is named, not the base64" || bad "path character"

for p in ../out /etc/x a/../../out .git/hooks/pre-commit; do
  new_job
  ! deps WORKDIR=app FILES="$p=$(b64 x)" && grep -q 'inside the project' "$t/job/log" && ok "refused: $p" || bad "path $p"
done
new_job; mkdir "$t/job/outside"; ln -s ../outside "$t/job/app/link"; ln -s ../outside/f "$t/job/app/file"
for p in link/sub/f file; do
  ! deps WORKDIR=app FILES="$p=$(b64 x)" && grep -q 'symbolic link' "$t/job/log" && [[ -z $(ls -A "$t/job/outside") ]] \
    && ok "refused: $p, a symbolic link" || bad "symbolic link $p"
done
new_job
! deps WORKDIR=app FILES='.env=API_URL=https://x' && grep -q "entry 1 isn't path=base64" "$t/job/log" && ok "plain text instead of base64 is refused" || bad "plain text"

if command -v ssh-agent >/dev/null; then
  new_job; ssh-keygen -q -t ed25519 -N '' -C git@github.com:acme/lib.git -f "$t/key" </dev/null
  deps PRIVATE_KEY="$(cat "$t/key")" KNOWN_HOSTS="github.com $(cut -d' ' -f1,2 "$t/key.pub")" && grep -qx ssh=default "$t/job/out" \
    && grep -q SSH_AUTH_SOCK "$t/job/env" && grep -q 'deploy key for github.com/acme/lib' "$t/job/log" && ok "an SSH key goes to auth/ssh" || bad "ssh key"
  run auth/cleanup/cleanup.sh && grep -q 'Stopped ssh-agent' "$t/job/log" && ok "cleanup stops its agent" || bad "cleanup: agent"
fi
echo "$((checks - n)) of $checks passed"
exit $((n > 0))
