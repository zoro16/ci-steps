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

# Infracost binary, checksum-pinned and cached.
declare -A sums=(
  [v0.10.54-amd64]=5345f721ec2df7b1ab851a3417906542b2379d01e6fd0f532a4f6d5361be529b
  [v0.10.54-arm64]=4bb5decfb7a188549dedae3f2d4dc835925635aff49158b775ac0485f2d9d50c
)
a=$(arch)
sum=${sums[$VERSION-$a]:-}
[[ -n $sum ]] || die "no pinned checksum for infracost $VERSION ($a)"
dir=$(cache_dir "infracost/$VERSION")
bin=$dir/infracost-linux-$a
if [[ ! -x $bin ]]; then
  fetch "https://github.com/infracost/infracost/releases/download/$VERSION/infracost-linux-$a.tar.gz" "$sum" "$dir/infracost.tar.gz"
  tar -xzf "$dir/infracost.tar.gz" -C "$dir"
fi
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
basic=$(printf 'x-access-token:%s' "$GH_TOKEN" | base64 -w0)
mask "$basic"
GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0="http.$url/.extraheader" GIT_CONFIG_VALUE_0="AUTHORIZATION: basic $basic" \
  git fetch -q --no-tags --depth 1 origin "+refs/heads/$BASE_REF:refs/ci-steps/cost-base" || die "could not fetch $BASE_REF"
git worktree add -q --detach "$base" refs/ci-steps/cost-base
trap 'git worktree remove --force "$base" >/dev/null 2>&1 || true' EXIT
(cd "$base" && "$bin" breakdown "${args[@]}" --format json --out-file "$out/base.json") || die "infracost failed on $BASE_REF"
"$bin" diff "${args[@]}" --compare-to "$out/base.json" --format json --out-file "$out/diff.json" \
  || die "infracost failed on the pull request"

total=$(jq -r '.totalMonthlyCost // "0"' "$out/diff.json")
diff=$(jq -r '.diffTotalMonthlyCost // "0"' "$out/diff.json")
{ echo "monthly-cost=$total"; echo "monthly-diff=$diff"; } >>"$GITHUB_OUTPUT"
"$bin" output --path "$out/diff.json" --format github-comment >>"$GITHUB_STEP_SUMMARY" || true
echo "monthly cost: $total USD ($diff USD vs $BASE_REF)"

if [[ $COMMENT == true && $(forge) != github ]]; then
  echo "::warning::infracost can't comment on Forgejo pull requests: the cost is in the job summary only"
elif [[ $COMMENT == true ]]; then
  "$bin" comment github --path "$out/diff.json" --repo "$GITHUB_REPOSITORY" --pull-request "$PR" \
    --github-token "$GH_TOKEN" --github-api-url "${GITHUB_API_URL:-https://api.github.com}" --behavior update \
    || die "could not comment on pull request #$PR (needs pull-requests write)"
fi

if [[ -n $FAIL_ABOVE ]] && awk -v d="$diff" -v m="$FAIL_ABOVE" 'BEGIN { exit !(d + 0 > m + 0) }'; then
  die "monthly cost goes up by $diff USD, more than fail-above ($FAIL_ABOVE USD)"
fi
