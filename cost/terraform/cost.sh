#!/usr/bin/env bash
# Infracost: base branch vs pull request, one pull request comment, optional threshold.
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/common.sh"
set -euo pipefail

if [[ -z ${INFRACOST_API_KEY:-} ]]; then
  echo "::notice::no Infracost API key (secret not set, or a pull request from a fork): cost check skipped"
  exit 0
fi
mask "$INFRACOST_API_KEY"
[[ -n ${PR:-} && -n ${BASE_REF:-} ]] || die "cost/terraform runs on pull_request events"
[[ -z $FAIL_ABOVE || $FAIL_ABOVE =~ ^[0-9]+([.][0-9]+)?$ ]] || die "fail-above must be a number of USD, not '$FAIL_ABOVE'"

# Infracost, checksum-verified and cached (lib/tools.txt).
tool_fetch infracost "$VERSION"
bin=$TOOL_BIN
export INFRACOST_SKIP_UPDATE_CHECK=true INFRACOST_NO_COLOR=true

# What to price: an infracost.yml, or a directory plus its tfvars.
args=()
if [[ -n $CONFIG ]]; then
  [[ -f $CONFIG ]] || die "config-file $CONFIG not found"
  args=(--config-file "$PWD/$CONFIG")
else
  args=(--path "$WORKDIR")
  while IFS= read -r f; do
    if [[ -n ${f// /} ]]; then args+=(--terraform-var-file "$f"); fi
  done <<<"$VAR_FILES"
fi

# The base branch, in a worktree, priced with the same relative paths (and this pull request's project list).
out=$(mktemp -d "${RUNNER_TEMP:?}/infracost.XXXXXX")
base=$out/base
url="${GITHUB_SERVER_URL:?}/${GITHUB_REPOSITORY:?}"
basic=$(printf 'x-access-token:%s' "$GH_TOKEN" | base64 | tr -d '\n')
mask "$basic"
# With a user name in it, no insteadOf of auth/ssh takes the URL to SSH, where the key may not read this repository.
origin=$(git config remote.origin.url) && origin=${origin/#https:\/\//https://x-access-token@}
GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0="http.$url/.extraheader" GIT_CONFIG_VALUE_0="AUTHORIZATION: basic $basic" \
  git fetch -q --no-tags --depth 1 "$origin" "+refs/heads/$BASE_REF:refs/ci-steps/cost-base" || die "could not fetch $BASE_REF"
git worktree add -q --detach "$base" refs/ci-steps/cost-base
trap 'git worktree remove --force "$base" >/dev/null 2>&1 || true' EXIT
(cd "$base" && "$bin" breakdown "${args[@]}" --format json --out-file "$out/base.json") || die "infracost failed on $BASE_REF"
"$bin" diff "${args[@]}" --compare-to "$out/base.json" --format json --out-file "$out/diff.json" \
  || die "infracost failed on the pull request"

# A project it could not read (a missing variable, a module it can't fetch) counts as 0, and the exit code is 0 too.
# A diff's errors are the base branch's too (pastErrors): those must not stop the pull request that fixes them.
errors() {
  jq -r '.projects[]? | .name as $n | .metadata | (.currentErrors // (if .pastErrors then [] else .errors end))[]?
    | "\($n): \(.message | tostring | gsub("\n"; " "))"' "$1"
}
bad=$(errors "$out/diff.json")
[[ -z $bad ]] || { echo "$bad"; die "infracost could not price every project: $(head -1 <<<"$bad")"; }
bad=$(errors "$out/base.json")
if [[ -n $bad ]]; then echo "$bad"; echo "::warning::infracost could not price every project on $BASE_REF, so the difference leaves those projects out, for fail-above too: $(head -1 <<<"$bad")"; fi

total=$(jq -r '.totalMonthlyCost // "0"' "$out/diff.json")
diff=$(jq -r '.diffTotalMonthlyCost // "0"' "$out/diff.json")
{ echo "monthly-cost=$total"; echo "monthly-diff=$diff"; } >>"$GITHUB_OUTPUT"
"$bin" output --path "$out/diff.json" --format github-comment >>"$GITHUB_STEP_SUMMARY" || true
echo "monthly cost: $total USD ($diff USD vs $BASE_REF)"

if [[ $COMMENT == true && $(forge) != github ]]; then
  echo "::warning::infracost can't comment on Forgejo pull requests: the cost is in the job summary only"
elif [[ $COMMENT == true ]]; then
  token=(--github-token "$GH_TOKEN")  # argv: infracost takes it no other way
  "$bin" comment github --path "$out/diff.json" --repo "$GITHUB_REPOSITORY" --pull-request "$PR" \
    "${token[@]}" --github-api-url "${GITHUB_API_URL:-https://api.github.com}" --behavior update \
    || die "could not comment on pull request #$PR (needs pull-requests write)"
fi

if [[ -n $FAIL_ABOVE ]] && awk -v d="$diff" -v m="$FAIL_ABOVE" 'BEGIN { exit !(d + 0 > m + 0) }'; then
  die "monthly cost goes up by $diff USD, more than fail-above ($FAIL_ABOVE USD)"
fi
