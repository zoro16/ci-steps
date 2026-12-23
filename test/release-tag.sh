#!/usr/bin/env bash
# promote.yml's tag trigger: the step that turns a release tag into the version, run against a scratch repository.
# mobile-release.yml has a copy of the step: it must stay the same.
# A <prefix><semver> tag on main passes; one on a commit only on another branch, or not a semver, fails.
# Env: YQ_BIN (a local mikefarah yq v4; default: the pinned container image).
set -euo pipefail
cd "$(dirname "$0")/.."
YQ=mikefarah/yq:4.55.1@sha256:fa87b3ad7c976c0bed64906caf15d7038da29b47d70259a613aa7694de6dc71b
q='.jobs.version.steps[] | select(.id == "tag") | .run'
if [[ -n ${YQ_BIN:-} ]]; then step=$("$YQ_BIN" "$q" .github/workflows/promote.yml)
else step=$(docker run --rm -i -v "$PWD:/w:ro" -w /w "$YQ" "$q" .github/workflows/promote.yml); fi
[[ -n $step && $step != null ]] || { echo "✗ no step with id tag in promote.yml's version job"; exit 1; }
if [[ -n ${YQ_BIN:-} ]]; then copy=$("$YQ_BIN" "$q" .github/workflows/mobile-release.yml)
else copy=$(docker run --rm -i -v "$PWD:/w:ro" -w /w "$YQ" "$q" .github/workflows/mobile-release.yml); fi
[[ $copy == "$step" ]] || { echo "✗ mobile-release.yml's tag step differs from promote.yml's: keep them the same"; diff <(echo "$step") <(echo "$copy") || true; exit 1; }
echo "✓ mobile-release.yml has promote.yml's tag step"

d=$(mktemp -d); trap 'rm -rf "$d"' EXIT
g() { git -C "$d/$1" -c user.name=t -c user.email=t@example.test "${@:2}"; }
git init -q -b main "$d/up"
g up commit -q --allow-empty -m one && g up tag v1.2.3 && g up tag api/v2.0.0
g up checkout -q -b feature && g up commit -q --allow-empty -m two && g up tag v9.9.9 && g up tag release-1
git clone -q "$d/up" "$d/co"
n=0
check() { # tag prefix want(pass|fail) [semver]
  g co checkout -q "$1"; : >"$d/out"
  if (cd "$d/co" && TAG=$1 PREFIX=$2 SIGNED_REF=refs/heads/main GITHUB_OUTPUT=$d/out bash -euo pipefail -c "$step") >"$d/log" 2>&1; then got=pass; else got=fail; fi
  if [[ $got != "$3" ]] || [[ -n ${4:-} && $(cat "$d/out") != "semver=$4" ]]; then
    echo "✗ $1 (prefix $2): $got, expected $3 ${4:-}"; sed 's/^/    /' "$d/log"; n=$((n + 1))
  else echo "✓ $1 (prefix $2): $got ${4:-}"; fi
}
check v1.2.3 v pass 1.2.3
check api/v2.0.0 api/v pass 2.0.0
check v9.9.9 v fail       # only on a feature branch
check release-1 v fail    # not <prefix><semver>
check api/v2.0.0 v fail   # wrong prefix
(( n == 0 ))
