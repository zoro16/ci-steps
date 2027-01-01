#!/usr/bin/env bash
# Set an image in a kustomize overlay (or a Helm values file) of a manifests repository, then push the commit or open
# a pull request.
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/common.sh"
set -euo pipefail
: "${REPOSITORY:?}" "${REF:?}" "${OVERLAY:?}" "${NAME:?}" "${MODE:?}"

[[ $MODE == push || $MODE == pr ]] || die "mode must be push or pr, not '$MODE'"
[[ -n $NEW_NAME || -n $TAG || -n $DIGEST ]] || die "set at least one of new-name, tag and digest"
[[ -z $DIGEST || $DIGEST =~ ^sha256:[0-9a-f]{64}$ ]] || die "digest must be sha256:<64 hex digits>, not '$DIGEST'"
[[ $OVERLAY != /* && /$OVERLAY/ != */../* ]] || die "overlay must be a path inside the repository, not '$OVERLAY'"

url=${URL:-$SERVER/$REPOSITORY.git}
if [[ -n $TOKEN ]]; then
  # Same as actions/checkout: an auth header from the environment, never in the URL, argv or .git/config.
  basic=$(printf 'x-access-token:%s' "$TOKEN" | base64 | tr -d '\n')
  mask "$TOKEN"; mask "$basic"
  export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0="http.$url.extraheader" GIT_CONFIG_VALUE_0="AUTHORIZATION: basic $basic"
elif [[ $url == http* ]]; then
  die "token is required to write to $url (the job's GITHUB_TOKEN can't write to another repository)"
fi

dir=$(mktemp -d "${RUNNER_TEMP:?}/manifests.XXXXXX")
git clone -q --depth 1 --branch "$REF" -- "$url" "$dir"
cd "$dir"
git config user.name 'github-actions[bot]'
git config user.email '41898282+github-actions[bot]@users.noreply.github.com'
[[ ${OVERLAY##*/} =~ ^(kustomization\.ya?ml|Kustomization)$ ]] && OVERLAY=$(dirname -- "$OVERLAY")  # the file, not its dir
k='' helm=false
for f in kustomization.yaml kustomization.yml Kustomization; do
  if [[ -f $OVERLAY/$f ]]; then k=$OVERLAY/$f; break; fi
done
if [[ -z $k && -f $OVERLAY && $OVERLAY =~ \.ya?ml$ ]]; then
  k=$OVERLAY helm=true  # a Helm values file: NAME is the key path of the image map (image, api.image, ...)
  [[ $NAME =~ ^[A-Za-z0-9_-]+(\.[A-Za-z0-9_-]+)*$ ]] || die "name must be a values key path like image or api.image for a values file, not '$NAME'"
  vpath=".\"${NAME//./\".\"}\""  # api.image -> ."api"."image" (the check above rules out quotes)
fi
[[ -n $k ]] || die "no kustomization.yaml in $OVERLAY, and it is not a values file, in $REPOSITORY@$REF"

# The images entry: only the fields given. A new tag without a digest drops an old digest, which would win over it.
export ENTRY
ENTRY=$(jq -nc --arg n "$NAME" --arg nn "$NEW_NAME" --arg t "$TAG" --arg d "$DIGEST" \
  '{name: $n} + ({newName: $nn, newTag: $t, digest: $d} | with_entries(select(.value != "")))')
# Helm: repository, tag and digest under the image map. A chart without a digest key gets the digest in the tag
# (1.2.3@sha256:...), which a "repository:tag" template renders as a pinned reference.
set_values() {
  # shellcheck disable=SC2016 # yq expression, not shell
  yq -i "(strenv(ENTRY) | from_json) as \$e | $vpath |= ("'
    (if (type == "!!map" or type == "!!null") then (. // {}) else error(strenv(NAME) + " is not a map") end)
    | (if ($e | has("newName")) then .repository = $e.newName else . end)
    | (if has("digest") then
         (if ($e | has("newTag")) then .tag = $e.newTag else . end) | .digest = ($e.digest // "")
       else
         ($e.newTag // ((.tag // "") | sub("@.*"; ""))) as $base
         | (if $base == "" then error("no tag to pin the digest to: set tag") else . end)
         | .tag = (if ($e | has("digest")) then $base + "@" + $e.digest else $base end)
       end))' "$k"
}
set_image() {
  if [[ $helm == true ]]; then set_values; return; fi
  yq -i '(strenv(ENTRY) | from_json) as $e
    | .images = (
        if ((.images // []) | any_c(.name == $e.name))
        then .images | map(
          if .name == $e.name
          then (. * $e) | (select(($e | has("newTag")) and ($e | has("digest") | not)) |= del(.digest))
          else . end)
        else (.images // []) + [$e] end)' "$k"
}
# refuse_older: with REFUSE_OLDER, end the job when the overlay runs a newer version than TAG. A tag that isn't a
# version can't be compared, and is replaced. Checked again after every rejected push: that is when a slower, older run
# would undo what a newer one just deployed.
refuse_older() {
  [[ ${REFUSE_OLDER:-false} == true && -n $TAG ]] || return 0
  local now
  if [[ $helm == true ]]; then now=$(yq "$vpath.tag // \"\"" "$k") || die "can't read the tag in $k"
  else now=$(yq '[.images[]? | select(.name == strenv(NAME)) | .newTag // ""] | .[0] // ""' "$k") || die "can't read the tag in $k"; fi
  now=${now%%@*}  # 1.2.3@sha256:... of a chart without a digest key
  if version_lt "$TAG" "$now"; then
    die "$OVERLAY already runs $now, newer than $TAG: nothing was changed. An older run finished late or was run again, or $now was released before this repository had release tags (then tag it on main: README, \"A project that already has versions\"). To go back to $TAG on purpose, deploy it without refuse-older (deploy.yml) or change $k."
  fi
}
# An entry that isn't there yet is added. That is right for an image's first deploy, and it is all that a wrong name does:
# Kustomize and a chart ignore an entry that matches nothing, and the old image goes on running.
if [[ $helm == true ]]; then
  [[ $(yq "$vpath | type" "$k") == '!!map' ]] \
    || echo "::warning::$OVERLAY had no $NAME: it was added. If the chart reads its image from another key, nothing changes: set the name (image-name in deploy.yml) to that key."
elif [[ $(yq '[.images[]? | select(.name == strenv(NAME))] | length' "$k") == 0 ]]; then
  echo "::warning::${k##*/} had no images entry for $NAME: it was added. If the manifests call the image something else, nothing changes: set the name (image-name in deploy.yml) to what stands after image: there, without the tag."
fi
msg=${MESSAGE:-"deploy $NAME ${TAG:-${DIGEST:-$NEW_NAME}} to $OVERLAY"}
# commit_change: edit and commit. Returns 1 only when the overlay already says this; any error ends the job (an edit
# that silently failed must not look like "nothing to deploy").
commit_change() {
  refuse_older
  set_image || die "could not set $NAME in $k"
  git add -- "$k" || die "git add $k failed"
  if git diff --cached --quiet; then return 1; fi
  git commit -qm "$msg" || die "git commit failed"
}

changed=true pr=''
if [[ $MODE == push ]]; then
  for attempt in 1 2 3 4 5; do
    commit_change || { changed=false; break; }
    if git push -q origin "HEAD:refs/heads/$REF"; then break; fi
    [[ $attempt -lt 5 ]] || die "push to $REF was rejected 5 times"
    echo "push rejected (another change landed first), redoing the edit on top of it"
    sleep $((attempt * 2))
    git fetch -q --depth 1 origin "$REF" || die "fetching $REF failed"
    git reset -q --hard FETCH_HEAD || die "resetting to $REF failed"
  done
else
  ref=${TAG:-${DIGEST:7:12}}
  # NAME too: a second image with the same tag would replace the first one's pull request.
  branch="ci-steps/deploy/${OVERLAY//\//-}/${NAME//[^A-Za-z0-9._-]/-}-${ref:-${NEW_NAME##*/}}"
  if commit_change; then
    git push -q -f origin "HEAD:refs/heads/$branch"
    api() { curl -fsS --proto '=https,http' -H @- -H 'Accept: application/vnd.github+json' "$@" <<<"Authorization: Bearer $TOKEN"; }
    body=$(jq -nc --arg t "$msg" --arg h "$branch" --arg b "$REF" \
      --arg run "${GITHUB_SERVER_URL:-}/${GITHUB_REPOSITORY:-}/actions/runs/${GITHUB_RUN_ID:-}" \
      '{title: $t, head: $h, base: $b, body: "Opened by ci-steps/deploy/manifests in \($run)."}')
    # 422 = a pull request for this branch is already open (a re-run): use that one.
    pr=$(api -X POST "$API/repos/$REPOSITORY/pulls" -d "$body" | jq -r .html_url) \
      || pr=$(if [[ $(forge) == github ]]; then api "$API/repos/$REPOSITORY/pulls?state=open&head=${REPOSITORY%%/*}:$branch"
              else api "$API/repos/$REPOSITORY/pulls?state=open&limit=50"; fi | jq -r --arg b "$branch" '[.[] | select(.head.ref == $b)][0].html_url // empty') \
      || true
    [[ -n $pr ]] || die "pushed $branch but could not open a pull request against $REF"
  else
    changed=false
  fi
fi

commit=$(git rev-parse HEAD)
if [[ $changed == true && $helm == true ]]; then echo "$k: $(yq -o=json -I0 "$vpath" "$k") at $commit"
elif [[ $changed == true ]]; then echo "$k: $(yq -o=json -I0 '.images[] | select(.name == strenv(NAME))' "$k") at $commit"
else echo "$k already sets $NAME this way; nothing to do"; fi
{
  echo "commit=$commit"; echo "changed=$changed"; echo "pull-request-url=$pr"; echo "path=$dir"
} >>"$GITHUB_OUTPUT"
{
  echo "### Manifests: $REPOSITORY/$OVERLAY"
  if [[ -n $pr ]]; then echo "Pull request: $pr"; elif [[ $changed == true ]]; then echo "Pushed \`${commit:0:7}\` to \`$REF\`"; else echo 'Already up to date.'; fi
} >>"$GITHUB_STEP_SUMMARY"
