#!/usr/bin/env bash
# Release tags (GitHub Flow): version/tag against a scratch repository, and the workflows that release from a tag.
# A <prefix><semver> tag on main passes; one on a commit only on another branch, or not a semver, fails. Every
# workflow with a version job takes a tag's version from version/tag (id tag) and runs GitVersion only on branches,
# with the history version/tag needs.
# Env: YQ_BIN (a local mikefarah yq v4; default: the pinned container image).
set -euo pipefail
cd "$(dirname "$0")/.."
root=$PWD
YQ=mikefarah/yq:4.55.1@sha256:fa87b3ad7c976c0bed64906caf15d7038da29b47d70259a613aa7694de6dc71b
yq() { if [[ -n ${YQ_BIN:-} ]]; then command "$YQ_BIN" "$@"; else docker run --rm -i -v "$PWD:/w:ro" -w /w "$YQ" "$@"; fi; }
n=0
# shellcheck disable=SC2016 # expressions of the workflows
for wf in promote mobile-release node go rust ruby dotnet terraform docker; do
  f=.github/workflows/$wf.yml
  got=$(yq -o=json -I=0 '.jobs.version | [
    ([.steps[] | select(.id == "tag")][0] | [.uses, .if]),
    ([.steps[] | select(.id == "v")][0].if),
    ([.steps[] | select(.uses // "" | test("^actions/checkout@"))][0].with."fetch-depth"),
    ([.steps[] | select(.id == "tag")][0].with.ref)]' "$f")
  # The branch the tag must be on: the one CD signs on, or the default branch unless the caller names another.
  case $wf in promote|mobile-release) ref='${{ inputs.signed-ref }}' ;; *) ref='refs/heads/${{ inputs.release-branch || github.event.repository.default_branch }}' ;; esac
  want="[[\"\$/version/tag\",\"github.ref_type == 'tag'\"],\"github.ref_type != 'tag'\",0,\"$ref\"]"
  if [[ $got == "$want" ]]; then echo "✓ $wf.yml: release tags through version/tag"
  else echo "✗ $wf.yml's version job: got $got, want $want (version/tag on tags, GitVersion otherwise, fetch-depth 0, the branch)"; n=$((n + 1)); fi
done

d=$(mktemp -d); trap 'rm -rf "$d"' EXIT
g() { git -C "$d/$1" -c user.name=t -c user.email=t@example.test "${@:2}"; }
git init -q -b main "$d/up"
g up commit -q --allow-empty -m one && g up tag v1.2.3 && g up tag api/v2.0.0 && g up tag -a -m notes v1.2.4
g up checkout -q -b feature && g up commit -q --allow-empty -m two && g up tag v9.9.9 && g up tag release-1
g up checkout -q -b merged main && g up commit -q --allow-empty -m wrong && g up tag v1.3.0-inside && g up commit -q --allow-empty -m fixed
g up checkout -q main && g up merge -q --no-ff -m 'Merge pull request #1' merged && g up tag v1.3.0
git clone -q "$d/up" "$d/co"
check() { # tag prefix want(pass|fail) [semver] [ref_type]
  g co checkout -q "$1"; : >"$d/out"
  if (cd "$d/co" && REF_TYPE=${5:-tag} TAG=$1 PREFIX=$2 BRANCH_REF=refs/heads/main GITHUB_OUTPUT=$d/out "$root/version/tag/tag.sh") >"$d/log" 2>&1
  then got=pass; else got=fail; fi
  if [[ $got != "$3" ]] || [[ -n ${4:-} && $(head -1 "$d/out") != "semver=$4" ]]; then
    echo "✗ $1 (prefix $2): $got, expected $3 ${4:-}"; sed 's/^/    /' "$d/log"; n=$((n + 1))
  elif [[ $got == fail ]]; then echo "✓ $1 (prefix $2): fail: $(sed -n 's/^::error:://p' "$d/log")"
  else echo "✓ $1 (prefix $2): $got ${4:-}"; fi
}
check v1.2.3 v pass 1.2.3
check v1.2.4 v pass 1.2.4      # annotated tag
check api/v2.0.0 api/v pass 2.0.0
check v1.3.0 v pass 1.3.0      # a merge commit, and v1.2.3 above is behind it
check v1.3.0-inside v fail     # a commit inside the merged pull request
check v9.9.9 v fail            # only on a feature branch
check release-1 v fail         # not <prefix><semver>
check api/v2.0.0 v fail        # wrong prefix
check v1.2.3 v fail '' branch  # not a tag push
(( n == 0 ))
