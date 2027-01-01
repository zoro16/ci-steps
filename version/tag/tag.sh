#!/usr/bin/env bash
# The version of release tag TAG (REF_TYPE tag): PREFIX<semver>, on a commit of BRANCH_REF in the checkout.
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/common.sh"
[[ ${REF_TYPE:-} == tag ]] || die "version/tag runs on a release tag push (on: push: tags), not on a ${REF_TYPE:-?} ($TAG)"
v=${TAG#"$PREFIX"}
if [[ $TAG != "$PREFIX"* || ! $v =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$ ]]; then
  die "tag $TAG is not $PREFIX<semver> (tag-prefix '$PREFIX')"
fi
branch=${BRANCH_REF#refs/heads/}
git rev-parse -q --verify "refs/remotes/origin/$branch" >/dev/null || die "no origin/$branch in the checkout: check out with fetch-depth: 0"
[[ $(git rev-parse HEAD) == $(git rev-parse "refs/tags/$TAG^{commit}" 2>/dev/null) ]] || die "the checkout isn't the commit of tag $TAG"
git merge-base --is-ancestor HEAD "origin/$branch" \
  || die "$TAG is on a commit that isn't on $branch: CI and CD never ran on it. Tag a commit of $branch."
# The commits inside a merged pull request are ancestors too, but $branch never was one of them. (When a branch that had
# merged $branch is fast-forwarded onto it, $branch's own earlier commits look the same: git doesn't record which.)
head=$(git rev-parse HEAD)
states=$(git rev-list --first-parent "origin/$branch")
grep -qx "$head" <<<"$states" \
  || die "$TAG is on ${head:0:12}, which came into $branch through a merge: as far as git can tell, $branch itself was never at it. Tag the merge commit, or a later commit of $branch."
{ echo "semver=$v"; echo "tag=$TAG"; } >>"$GITHUB_OUTPUT"
echo "release $v from tag $TAG ($(git rev-parse --short HEAD) on $branch)"
