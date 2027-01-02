#!/usr/bin/env bash
# release/npm against a fake npm: who can see the published package (a private one must never become public by
# default), provenance only where npm supports it, and the version and tag it publishes.
set -euo pipefail
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
fails=0
pass() { echo "ok: $*"; }
fail() { echo "FAIL: $*"; fails=$((fails + 1)); }

# The fake registry: SEEN is what it says about the package (public, private, missing or down).
mkdir "$work/bin" "$work/pkg" "$work/rt"
cat >"$work/bin/npm" <<'FAKE'
#!/bin/sh
echo "$*" >>"$CALLS"
case $1 in
  -v) echo "${NPM:-11.6.0}" ;;
  version) jq --arg v "$2" '.version = $v' package.json >p && mv p package.json ;;
  view) [ "$3" != dist.integrity ] || { [ -n "$THERE" ] && echo "$THERE"; exit; }
    case $SEEN in public|private) echo "$2" ;; missing) echo "npm error code E404" >&2; exit 1 ;; *) echo "npm error code ETIMEDOUT" >&2; exit 1 ;; esac ;;
  access) case $SEEN in public|private) echo "$4: $SEEN" ;; *) echo "npm error code E404" >&2; exit 1 ;; esac ;;
  pack) echo "> x@1.2.3 prepack"; echo built; [ -n "$PACKED" ] && echo "$PACKED" >"$3/x-1.2.3.tgz" ;;  # the package's scripts print too
  publish | stage) [ -z "$PUBLISH_FAILS" ] || { echo "npm error You cannot publish over the previously published versions: 1.2.3." >&2; exit 1; } ;;
esac
FAKE
chmod +x "$work/bin/npm"
manifest() { jq -n --arg n "$1" --argjson p "${2:-null}" '{name: $n, version: "0.0.0"} + (if $p then {publishConfig: $p} else {} end)' >"$work/pkg/package.json"; }
# publish [VAR=value...]: a token publish from a GitHub repository that isn't public, with an OIDC token at hand.
publish() {
  : >"$work/calls"; : >"$work/out"
  (cd "$work/pkg" && env PATH="$work/bin:$PATH" CALLS="$work/calls" RUNNER_TEMP="$work/rt" GITHUB_OUTPUT="$work/out" GITHUB_STEP_SUMMARY="$work/summary" \
    GITHUB_SERVER_URL=https://github.com GITHUB_ACTIONS=true ACTIONS_ID_TOKEN_REQUEST_URL=https://oidc.example.test SEEN=private \
    VERSION=1.2.3 TOKEN=secret-token REGISTRY=https://registry.example.test DIST_TAG=auto ACCESS='' PROVENANCE=auto DRY_RUN=false PACKAGE='' REPO_PRIVATE=true "$@" \
    "$BASH" "$root/release/npm/publish.sh") >"$work/log" 2>&1
}
# is NAME ARGS [VAR=value...]: it publishes with exactly these arguments after the registry.
is() {
  local name=$1 want="publish --registry https://registry.example.test $2"; shift 2
  if ! publish "$@"; then fail "$name: failed: $(tail -2 "$work/log")"
  elif [[ $(grep '^publish' "$work/calls") == "$want" ]]; then pass "$name"
  else fail "$name: npm $(grep '^publish' "$work/calls")"; fi
}
refused() {  # NAME TEXT [VAR=value...]
  local name=$1 text=$2; shift 2
  if publish "$@"; then fail "$name: published"; elif grep -q '^publish' "$work/calls"; then fail "$name: called npm publish"
  elif grep -qF -- "$text" "$work/log"; then pass "$name"; else fail "$name: $(tail -2 "$work/log")"; fi
}

manifest @acme/x
# Staged: npm stage publish with the same arguments, by an npm that has it, and the summary says who has to act.
staged() { publish STAGED=true "$@"; }
if staged && grep -qx 'install -g --silent npm@11.21.3' "$work/calls" && grep -qx 'stage publish --registry https://registry.example.test --tag latest' "$work/calls" && ! grep -q '^publish' "$work/calls" \
  && grep -q 'waits for a maintainer' "$work/log" && grep -q 'until a maintainer approves it' "$work/summary"; then pass "staged: npm stage publish"; else fail "staged: $(cat "$work/log" "$work/calls")"; fi
if staged NPM=11.15.0 && ! grep -q '^install' "$work/calls"; then pass "staged: npm 11.15 has it"; else fail "staged, npm 11.15: $(cat "$work/calls")"; fi
if staged PUBLISH_FAILS=1; then fail "staged twice: passed"; elif grep -q 'the version is taken: approve it' "$work/log"; then pass "staged: a version that is staged already"; else fail "staged twice: $(cat "$work/log")"; fi
if publish REGISTRY=https://registry.npmjs.org && grep -q '^::warning title=npm tokens::' "$work/log" && publish && ! grep -q 'title=npm tokens' "$work/log" && staged REGISTRY=https://registry.npmjs.org && ! grep -q 'title=npm tokens' "$work/log"; then
  pass "a token on npmjs.com: a warning that direct publishing ends; not elsewhere, nor staged"; else fail "token warning: $(cat "$work/log")"; fi
# A tarball from another job: the package it is must be the one this repository has.
mkdir -p "$work/tar/package" && echo '{"name": "@acme/other", "version": "1.2.3"}' >"$work/tar/package/package.json" && tar -czf "$work/other.tgz" -C "$work/tar" package
if publish PACKAGE="$work/other.tgz" NAME=@acme/other && grep -q '^publish /.*other.tgz' "$work/calls" && publish PACKAGE="$work/other.tgz" NAME=; then pass "a tarball with the name asked for, or none asked"; else fail "tarball: $(cat "$work/log")"; fi
refused "a tarball of another package" 'is the package @acme/other, not @acme/x: nothing was published' PACKAGE="$work/other.tgz" NAME=@acme/x
is "a private package stays private: no --access, no provenance" "--tag latest"
is "a public package from a private repository keeps its visibility, without provenance" "--tag latest" SEEN=public
refused "the first publish from a private repository must say who sees it" 'set access to restricted or public' SEEN=missing
refused "an unknown repository visibility counts as private" 'set access to restricted or public' SEEN=missing REPO_PRIVATE=
refused "a registry that doesn't answer is not a first publish" "can't look up @acme/x" SEEN=down
is "access: restricted" "--access restricted --tag latest" SEEN=missing ACCESS=restricted
is "access: public, on purpose" "--access public --tag latest" ACCESS=public
is "a public repository: provenance for its public package" "--tag latest --provenance" SEEN=public REPO_PRIVATE=false
is "a public repository: none for its private package" "--tag latest" REPO_PRIVATE=false
is "a public repository: the first publish is public" "--access public --tag latest --provenance" SEEN=missing REPO_PRIVATE=false
is "no id-token permission: no provenance" "--tag latest" SEEN=public REPO_PRIVATE=false ACTIONS_ID_TOKEN_REQUEST_URL=
is "not on Forgejo: npm knows no provenance there" "--tag latest" SEEN=public REPO_PRIVATE=false GITHUB_SERVER_URL=https://forge.example.test FORGEJO_ACTIONS=true
is "provenance: false also stops npm's own" "--tag latest --provenance=false" SEEN=public REPO_PRIVATE=false PROVENANCE=false
is "trusted publishing: npm decides both" "--tag latest" TOKEN= SEEN=missing
if grep -q '^view' "$work/calls"; then fail "trusted publishing looked the package up without a token"; else pass "trusted publishing needs no lookup"; fi
is "a dry run publishes nothing with provenance" "--tag latest --dry-run" SEEN=public REPO_PRIVATE=false DRY_RUN=true
is "a pre-release gets the tag next" "--tag next" VERSION=1.2.3-rc.1
refused "a bad access value" 'access must be' ACCESS=private
refused "a bad version" 'not a semver' VERSION=1.2
manifest @acme/x '{"access": "restricted"}'
is "publishConfig.access of package.json counts" "--access restricted --tag latest" SEEN=missing
manifest x
is "a package without a scope is always public" "--access public --tag latest" SEEN=missing
publish; if grep -q 'package=x@1.2.3' "$work/out" && ! grep -q secret-token "$work/calls" "$work/log" "$work/rt"/*/npmrc; then pass "the token is only in the environment"
else fail "output or token: $(cat "$work/out" "$work/calls")"; fi
# A release that stopped after this step is run again: the same package is no error, another one is.
here="sha512-$(echo here | openssl dgst -sha512 -binary | base64 | tr -d '\n')"
if publish PUBLISH_FAILS=1 PACKED=here THERE="$here" && grep -q '^::notice::x@1.2.3 is in the registry already' "$work/log" && grep -q '(published by an earlier run)' "$work/summary"; then
  pass "a re-run after the package was published"; else fail "re-run: $(tail -3 "$work/log")"; fi
mkdir "$work/t" "$work/t/package"; echo '{"name": "x", "version": "1.2.3"}' >"$work/t/package/package.json"; tar -czf "$work/x.tgz" -C "$work/t" package
if publish PUBLISH_FAILS=1 PACKAGE="$work/x.tgz" THERE="sha512-$(openssl dgst -sha512 -binary "$work/x.tgz" | base64 | tr -d '\n')"; then pass "and of a packed tarball"; else fail "re-run, tarball: $(tail -3 "$work/log")"; fi
fails_with() { local n=$1 want=$2; shift 2; if publish "$@"; then fail "$n: passed"; elif grep -qF "$want" "$work/log"; then pass "$n"; else fail "$n: $(tail -3 "$work/log")"; fi; }
fails_with "another package with this version" 'is in the registry with other contents' PUBLISH_FAILS=1 PACKED=here THERE=sha512-OTHER==
fails_with "a package that can't be packed again: npm's own message" 'cannot publish over' PUBLISH_FAILS=1 THERE=sha512-OTHER==
fails_with "any other failure" 'cannot publish over' PUBLISH_FAILS=1
fails_with "a dry run that fails" 'cannot publish over' PUBLISH_FAILS=1 PACKED=here THERE="$here" DRY_RUN=true

if (( fails )); then echo "$fails check(s) failed"; exit 1; fi
echo "all npm publish checks passed"
