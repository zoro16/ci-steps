#!/usr/bin/env bash
# Create the tag and release PREFIX+VERSION at TARGET: gh on GitHub, the Forgejo / Gitea API elsewhere.
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/common.sh"
[[ $VERSION =~ ^[0-9]+\.[0-9]+\.[0-9]+([-+][0-9A-Za-z.+-]+)?$ ]] || die "not a semver: '$VERSION'"
tag="$PREFIX$VERSION"
echo "tag=$tag" >>"$GITHUB_OUTPUT"
pre=false
if [[ ${PRERELEASE:-auto} == true || (${PRERELEASE:-auto} == auto && $VERSION == *-*) ]]; then pre=true; fi

# The FILES globs, expanded only when a release is made (a re-run that finds the release doesn't need them).
assets=()
collect_assets() {
  shopt -s nullglob globstar
  local pattern matched
  while IFS= read -r pattern; do
    [[ -z $pattern ]] && continue
    # shellcheck disable=SC2206 # glob expansion intended
    matched=($pattern)
    (( ${#matched[@]} )) || die "no files match '$pattern'"
    assets+=("${matched[@]}")
  done <<<"${FILES:-}"
  shopt -u nullglob globstar
}

if [[ ${DRY_RUN:-false} == true ]]; then
  collect_assets
  for a in ${assets[@]+"${assets[@]}"}; do echo "would attach: $a"; done
  echo "dry run: would create release $tag at $TARGET on $(forge)"
  url=''
elif [[ $(forge) == github ]]; then
  if url=$(gh release view "$tag" --json url -q .url 2>/dev/null); then
    echo "::notice::release $tag already exists, skipping"
  else
    args=(--target "$TARGET" --title "$tag" --generate-notes)
    [[ ${DRAFT:-false} == true ]] && args+=(--draft)
    [[ $pre == true ]] && args+=(--prerelease)
    collect_assets
    url=$(gh release create "$tag" "${args[@]}" ${assets[@]+"${assets[@]}"})
  fi
else
  # Forgejo / Gitea: POST /repos/{owner}/{repo}/releases creates the tag at target_commitish too.
  api=${API_URL:?github.api_url is empty}; repo=${GH_REPO:?}
  auth=(-H "Authorization: token ${GH_TOKEN:?token is empty}")
  out=$(mktemp)
  status=$(curl -sS -o "$out" -w '%{http_code}' "${auth[@]}" "$api/repos/$repo/releases/tags/$tag") || die "can't reach $api"
  if [[ $status == 200 ]]; then
    url=$(jq -r .html_url "$out")
    echo "::notice::release $tag already exists, skipping"
  else
    [[ $status == 404 ]] || die "looking up release $tag: HTTP $status $(jq -r '.message // empty' "$out" 2>/dev/null)"
    collect_assets
    body=$(jq -cn --arg t "$tag" --arg c "$TARGET" --argjson d "${DRAFT:-false}" --argjson p "$pre" \
      '{tag_name: $t, target_commitish: $c, name: $t, body: "", draft: $d, prerelease: $p}')
    status=$(curl -sS -o "$out" -w '%{http_code}' -X POST "${auth[@]}" -H 'Content-Type: application/json' --data-binary "$body" "$api/repos/$repo/releases") \
      || die "can't reach $api"
    [[ $status == 201 ]] || die "creating release $tag: HTTP $status $(jq -r '.message // empty' "$out" 2>/dev/null)"
    url=$(jq -r .html_url "$out") id=$(jq -r .id "$out")
    # curl -F parses ; and " in a file name: upload through a fixed-name link, the real name goes in ?name= only.
    link=$(mktemp -d)/asset
    for a in ${assets[@]+"${assets[@]}"}; do
      name=$(basename "$a")
      ln -sfn "$(cd "$(dirname "$a")" && pwd)/$name" "$link"
      status=$(curl -sS -o "$out" -w '%{http_code}' -X POST "${auth[@]}" -F "attachment=@$link" \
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
