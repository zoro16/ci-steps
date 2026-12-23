#!/usr/bin/env bash
# Build number of the CD build of HEAD's tree: see action.yml.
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
commit=$(git log --format='%H %T' "$remote" | awk -v t="$tree" '$2 == t { print $1; exit }')
[[ -n $commit ]] || die "no commit on $branch has this source tree ($tree): CD never built it. Release a commit of $branch, or merge $branch without changes."
n=$(( $(git rev-list --count "$commit") + OFFSET ))
echo "build-number=$n" >>"$GITHUB_OUTPUT"
echo "commit=$commit" >>"$GITHUB_OUTPUT"
echo "CD built this tree as $(git rev-parse --short "$commit") on $branch: build number $n"
