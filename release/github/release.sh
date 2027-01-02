#!/usr/bin/env bash
# Create the tag and release PREFIX+VERSION at TARGET: gh on GitHub, the Forgejo / Gitea API elsewhere. A release or tag
# that exists already must be of TARGET's commit: then this is a re-run, and there is nothing to do.
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/common.sh"
FILES=${FILES:-}  # bash 5 stops at ${X//a/} of an unset X
[[ $VERSION =~ ^[0-9]+\.[0-9]+\.[0-9]+([-+][0-9A-Za-z.+-]+)?$ ]] || die "not a semver: '$VERSION'"
tag="$PREFIX$VERSION"
echo "tag=$tag" >>"$GITHUB_OUTPUT"
pre=false
if [[ ${PRERELEASE:-auto} == true || (${PRERELEASE:-auto} == auto && $VERSION == *-*) ]]; then pre=true; fi

# The FILES globs, expanded only when a release is made (a re-run that finds the release doesn't need them).
assets=()
collect_assets() {
  local pattern
  while IFS= read -r pattern; do
    [[ -z $pattern ]] && continue
    glob_paths "$pattern"
    (( ${#GLOB_PATHS[@]} )) || die "no files match '$pattern'"
    assets+=("${GLOB_PATHS[@]}")
  done <<<"${FILES:-}"
}

sha_re='^[0-9a-f]{40}([0-9a-f]{24})?$'
# same_commit WHAT SHA...: go on if WHAT, which exists, is of the commit to release ($want); any of the SHAs may match.
same_commit() {
  local what=$1 s at
  shift
  for s in "$@"; do at=$s; [[ $s != "$want" ]] || return 0; done
  if [[ $PREFIX == */* ]]; then
    # One project of a monorepo keeps its version over commits that don't touch it, so this can be right.
    echo "::warning::$what is of commit ${at:0:12}, not of this run's ${want:0:12}. Fine if nothing in this project changed since; if something did, it is not in the release."
    return 0
  fi
  die "$what is of commit ${at:0:12}, not of this run's ${want:0:12}: this commit was not released. Give it a new version."
}
# gh_get PATH JQ: a value from GitHub's API, or nothing when it answers 404.
gh_get() {
  local out='' err rc=0
  err=$(mktemp)
  out=$(gh api "$1" --jq "$2" 2>"$err") || rc=$?
  if [[ $rc != 0 ]]; then
    out=''
    grep -q 'HTTP 404' "$err" || { cat "$err" >&2; rm -f "$err"; die "could not look up $1"; }
  fi
  rm -f "$err"
  printf '%s' "$out"
}

if [[ ${DRY_RUN:-false} == true ]]; then
  collect_assets
  for a in ${assets[@]+"${assets[@]}"}; do echo "would attach: $a"; done
  echo "dry run: would create release $tag at $TARGET on $(forge)"
  url=''
elif [[ $(forge) == github ]]; then
  url='' at='' want=$TARGET draft=false
  if found=$(gh release view "$tag" --json url,targetCommitish,isDraft --jq '"\(.url) \(.isDraft) \(.targetCommitish)"' 2>/dev/null); then
    read -r url draft at <<<"$found"
  fi
  # The tag says which commit was released: an annotated one is an object of its own, which names the commit.
  ref=$(gh_get "repos/$GH_REPO/git/ref/tags/$tag" '"\(.object.type) \(.object.sha)"')
  if [[ -n $ref || -n $url ]] && ! [[ $want =~ $sha_re ]]; then
    want=$(gh_get "repos/$GH_REPO/commits/$TARGET" .sha)
    [[ -n $want ]] || die "target '$TARGET' is not a commit or branch of $GH_REPO"
  fi
  if [[ $ref == 'tag '* ]]; then
    commit=$(gh_get "repos/$GH_REPO/git/tags/${ref#tag }" .object.sha)
    same_commit "tag $tag" "${ref#tag }" "${commit:?tag $tag names no commit}"
  elif [[ -n $ref ]]; then
    same_commit "tag $tag" "${ref#* }"
  elif [[ $at =~ $sha_re ]]; then
    same_commit "draft release $tag" "$at"  # a draft has no tag yet
  fi
  if [[ -n $url && $draft == true && ${DRAFT:-false} != true ]]; then
    # With files, gh makes a draft, uploads, then publishes: a run that was killed in between leaves the draft.
    [[ -z ${FILES//[[:space:]]/} ]] || die "release $tag is a draft: an earlier run stopped while it uploaded the files, or someone made it by hand. Nothing is published. Delete the draft and run this again, or add what is missing and publish it yourself: $url"
    echo "::warning::release $tag is a draft, so it isn't published: $url"
  elif [[ -n $url ]]; then
    echo "::notice::release $tag already exists, skipping"
  else
    args=(--target "$TARGET" --title "$tag" --generate-notes)
    [[ ${DRAFT:-false} == true ]] && args+=(--draft)
    [[ $pre == true ]] && args+=(--prerelease)
    collect_assets
    err=$(mktemp)
    if ! url=$(gh release create "$tag" "${args[@]}" ${assets[@]+"${assets[@]}"} 2>"$err"); then
      cat "$err" >&2
      if [[ -z $ref ]] && grep -q 'HTTP 403' "$err"; then
        die "could not create tag $tag. The job needs contents: write, and the job token can't tag a commit whose workflow files differ from those on every branch: then push the tag yourself (git tag $tag $TARGET && git push origin $tag) and run this again."
      fi
      die "could not create release $tag"
    fi
    cat "$err" >&2; rm -f "$err"
  fi
else
  # Forgejo / Gitea: POST /repos/{owner}/{repo}/releases creates the tag at target_commitish too.
  api=${API_URL:?github.api_url is empty}; repo=${GH_REPO:?}
  : "${GH_TOKEN:?token is empty}"
  api_curl() { curl -sS -H @- "$@" <<<"Authorization: token $GH_TOKEN"; }  # the token on stdin, not as an argument
  out=$(mktemp) want=$TARGET
  status=$(api_curl -o "$out" -w '%{http_code}' "$api/repos/$repo/tags/$tag") || die "can't reach $api"
  if [[ $status == 200 ]]; then
    tagged=$(jq -r '[.id, .commit.sha] | map(strings) | join(" ")' "$out")
    if ! [[ $want =~ $sha_re ]]; then
      api_curl -o "$out" "$api/repos/$repo/commits?limit=1&sha=$(jq -rn --arg r "$TARGET" '$r | @uri')" || die "can't reach $api"
      want=$(jq -r '.[0].sha // empty' "$out" 2>/dev/null) || want=''
      [[ -n $want ]] || die "target '$TARGET' is not a commit or branch of $repo"
    fi
    # shellcheck disable=SC2086 # two SHAs: the tag's own and its commit's
    same_commit "tag $tag" $tagged
  elif [[ $status != 404 ]]; then
    die "looking up tag $tag: HTTP $status $(jq -r '.message // empty' "$out" 2>/dev/null)"
  fi
  status=$(api_curl -o "$out" -w '%{http_code}' "$api/repos/$repo/releases/tags/$tag") || die "can't reach $api"
  if [[ $status == 200 ]]; then
    url=$(jq -r .html_url "$out")
    echo "::notice::release $tag already exists, skipping"
  else
    [[ $status == 404 ]] || die "looking up release $tag: HTTP $status $(jq -r '.message // empty' "$out" 2>/dev/null)"
    collect_assets
    body=$(jq -cn --arg t "$tag" --arg c "$TARGET" --argjson d "${DRAFT:-false}" --argjson p "$pre" \
      '{tag_name: $t, target_commitish: $c, name: $t, body: "", draft: $d, prerelease: $p}')
    status=$(api_curl -o "$out" -w '%{http_code}' -X POST -H 'Content-Type: application/json' --data-binary "$body" "$api/repos/$repo/releases") \
      || die "can't reach $api"
    [[ $status == 201 ]] || die "creating release $tag: HTTP $status $(jq -r '.message // empty' "$out" 2>/dev/null)"
    url=$(jq -r .html_url "$out") id=$(jq -r .id "$out")
    # curl -F parses ; and " in a file name: upload through a fixed-name link, the real name goes in ?name= only.
    link=$(mktemp -d)/asset
    for a in ${assets[@]+"${assets[@]}"}; do
      name=$(basename "$a")
      ln -sfn "$(cd "$(dirname "$a")" && pwd)/$name" "$link"
      status=$(api_curl -o "$out" -w '%{http_code}' -X POST -F "attachment=@$link" \
        "$api/repos/$repo/releases/$id/assets?name=$(jq -rn --arg n "$name" '$n | @uri')") || die "can't upload $name"
      [[ $status == 201 ]] || die "uploading $name: HTTP $status $(jq -r '.message // empty' "$out" 2>/dev/null)"
      echo "attached $name"
    done
    rm -rf "$(dirname "$link")"
  fi
  rm -f "$out"
fi
echo "url=$url" >>"$GITHUB_OUTPUT"
if [[ -n $url ]]; then echo "### Release [$tag]($url)" >>"$GITHUB_STEP_SUMMARY"; else echo "### Release $tag — dry run" >>"$GITHUB_STEP_SUMMARY"; fi
