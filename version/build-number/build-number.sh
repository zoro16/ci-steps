#!/usr/bin/env bash
# Build number of the CD build of HEAD's tree, and (with VERSION) a check that CD built that version: see action.yml.
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/common.sh"
branch=${REF:-refs/heads/main}; branch=${branch#refs/heads/}
[[ ${OFFSET:=0} =~ ^[0-9]+$ ]] || die "offset must be a number"
[[ $(git rev-parse --is-shallow-repository) == false ]] || die "the build number counts commits: check out with fetch-depth 0"
remote=refs/remotes/origin/$branch
git rev-parse -q --verify "$remote" >/dev/null || remote=refs/heads/$branch
git rev-parse -q --verify "$remote" >/dev/null || die "no $branch branch in the checkout"
tree=$(git rev-parse 'HEAD^{tree}')
# Newest first: of two commits with this tree (a revert of a revert), CD's last build of it has the higher number.
# awk reads to the end: leaving at the first match would kill git log with SIGPIPE, and pipefail this script.
commit=$(git log --format='%H %T' "$remote" | awk -v t="$tree" '$2 == t && !found { print $1; found = 1 }')
[[ -n $commit ]] || die "no commit on $branch has this source tree ($tree): CD never built it. Release a commit of $branch, or merge $branch without changes."
n=$(( $(git rev-list --count "$commit") + OFFSET ))
echo "CD built this tree as $(git rev-parse --short "$commit") on $branch: build number $n"

# mobile.yml records the X.Y.Z it builds in the name of an artifact of the CD run: mobile-version-1.4.0. The version is
# fixed in the binaries, so a release under another number would fail in one store after another had already shipped.
if [[ -n ${VERSION:-} ]]; then
  [[ $VERSION =~ ^([0-9]+\.[0-9]+\.[0-9]+)([-+].*)?$ ]] || die "not a semver: '$VERSION'"
  want=${BASH_REMATCH[1]}
  : "${GITHUB_REPOSITORY:?}" "${GH_TOKEN:?token is required to check the version CD built}"
  get() {
    curl_ok --retry 2 -H @- -H 'Accept: application/vnd.github+json' \
      "${GITHUB_API_URL:-https://api.github.com}/repos/$GITHUB_REPOSITORY/actions/$1" <<<"Authorization: Bearer $GH_TOKEN"
  }
  runs=$(get "runs?head_sha=$commit&per_page=100") || die "can't list the workflow runs of $commit (the job needs actions: read)"
  built=''
  # Runs on the CD branch only: a pull request's run can have this head commit too, with workflows of its own.
  for run in $(jq -r --arg b "$branch" '.workflow_runs[] | select((.event | IN("push", "workflow_dispatch", "schedule", "repository_dispatch"))
    and .head_branch == $b and .head_repository.full_name == .repository.full_name) | .id' <<<"$runs"); do
    names=$(get "runs/$run/artifacts?per_page=100") || die "can't list the artifacts of run $run"
    built+=$(jq -r '.artifacts[].name | select(startswith("mobile-version-")) | ltrimstr("mobile-version-") + " "' <<<"$names" | tr -d '\n')
  done
  if [[ -z $built ]]; then
    echo "::warning::CD recorded no version for ${commit:0:12} (built by ci-steps v1.8.1 or older, the run was deleted, or it never ran: a concurrency group without queue: max drops waiting runs), so this can't check that it built $want."
  elif [[ " $built" != *" $want "* ]]; then
    die "CD built version ${built% } of this source, not $want, and the version is fixed in the builds. Nothing was released. Release it as ${built%% *}, or get CD to build $want first (e.g. a merge with '+semver: minor' in its message)."
  else echo "CD built it as version $want"; fi
fi
echo "build-number=$n" >>"$GITHUB_OUTPUT"
echo "commit=$commit" >>"$GITHUB_OUTPUT"
