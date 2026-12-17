#!/usr/bin/env bash
# Set an image in a kustomize overlay of a manifests repository, then push the commit or open a pull request.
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
  basic=$(printf 'x-access-token:%s' "$TOKEN" | base64 -w0)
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
k=''
for f in kustomization.yaml kustomization.yml Kustomization; do
  if [[ -f $OVERLAY/$f ]]; then k=$OVERLAY/$f; break; fi
done
[[ -n $k ]] || die "no kustomization.yaml in $OVERLAY of $REPOSITORY@$REF"

# The images entry: only the fields given. A new tag without a digest drops an old digest, which would win over it.
export ENTRY
ENTRY=$(jq -nc --arg n "$NAME" --arg nn "$NEW_NAME" --arg t "$TAG" --arg d "$DIGEST" \
  '{name: $n} + ({newName: $nn, newTag: $t, digest: $d} | with_entries(select(.value != "")))')
set_image() {
  yq -i '(strenv(ENTRY) | from_json) as $e
    | .images = (
        if ((.images // []) | any_c(.name == $e.name))
        then .images | map(
          if .name == $e.name
          then (. * $e) | (select(($e | has("newTag")) and ($e | has("digest") | not)) |= del(.digest))
          else . end)
        else (.images // []) + [$e] end)' "$k"
}
msg=${MESSAGE:-"deploy $NAME ${TAG:-${DIGEST:-$NEW_NAME}} to $OVERLAY"}
# commit_change: edit and commit. Returns 1 only when the overlay already says this; any error ends the job (an edit
# that silently failed must not look like "nothing to deploy").
commit_change() {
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
  branch="ci-steps/deploy/${OVERLAY//\//-}/${ref:-${NEW_NAME##*/}}"
  if commit_change; then
    git push -q -f origin "HEAD:refs/heads/$branch"
    api() { curl -fsS --proto '=https,http' -H "Authorization: Bearer $TOKEN" -H 'Accept: application/vnd.github+json' "$@"; }
    body=$(jq -nc --arg t "$msg" --arg h "$branch" --arg b "$REF" \
      --arg run "${GITHUB_SERVER_URL:-}/${GITHUB_REPOSITORY:-}/actions/runs/${GITHUB_RUN_ID:-}" \
      '{title: $t, head: $h, base: $b, body: "Opened by ci-steps/deploy/manifests in \($run)."}')
    # 422 = a pull request for this branch is already open (a re-run): use that one.
    pr=$(api -X POST "$API/repos/$REPOSITORY/pulls" -d "$body" | jq -r .html_url) \
      || pr=$(api "$API/repos/$REPOSITORY/pulls?state=open&head=${REPOSITORY%%/*}:$branch" | jq -r '.[0].html_url // empty') \
      || true
    [[ -n $pr ]] || die "pushed $branch but could not open a pull request against $REF"
  else
    changed=false
  fi
fi

commit=$(git rev-parse HEAD)
if [[ $changed == true ]]; then echo "$k: $(yq -o=json -I0 '.images[] | select(.name == strenv(NAME))' "$k") at $commit"
else echo "$k already sets $NAME this way; nothing to do"; fi
{
  echo "commit=$commit"; echo "changed=$changed"; echo "pull-request-url=$pr"; echo "path=$dir"
} >>"$GITHUB_OUTPUT"
{
  echo "### Manifests: $REPOSITORY/$OVERLAY"
  if [[ -n $pr ]]; then echo "Pull request: $pr"; elif [[ $changed == true ]]; then echo "Pushed \`${commit:0:7}\` to \`$REF\`"; else echo 'Already up to date.'; fi
} >>"$GITHUB_STEP_SUMMARY"
