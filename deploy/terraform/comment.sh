#!/usr/bin/env bash
# Show the driver's report (or a failure note) in the step summary and on the pull request. MODE plan: one comment per
# target, created or updated, whose first line records the commit and the plan id (what a merge may apply). MODE
# apply: a new comment with the result on the merged pull request. Without PR_NUMBER only the summary is written.
# Env: MODE, TARGET, REPORT, PR_NUMBER, HEAD_SHA, PLAN_ID, CHANGED, TF_VARS (values that must not be shown), GH_TOKEN.
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/common.sh"
# shellcheck source=deploy/terraform/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

: "${TARGET:?}" "${REPORT:?}" "${MODE:?}"
run="${GITHUB_SERVER_URL:-https://github.com}/${GITHUB_REPOSITORY:-}/actions/runs/${GITHUB_RUN_ID:-}"
[[ -s $REPORT ]] || printf '❌ **%s**: terraform failed, see the [log](%s)\n' "$TARGET" "$run" >"$REPORT"
# The runner hides the tf-vars values in the log only, and Terraform prints a variable that isn't marked sensitive. Short
# values, numbers and true / false are no secrets, and would blot out unrelated text.
while IFS= read -r line; do
  value=${line#*=}
  [[ $line == *=* && ${#value} -ge 6 && ! $value =~ ^([0-9.]+|false)$ ]] || continue
  jq -Rsrj --arg v "$value" '($v | tojson | .[1:-1]) as $quoted | split($v) | join("***") | split($quoted) | join("***")' "$REPORT" >"$REPORT.hidden"
  cat "$REPORT.hidden" >"$REPORT"; rm "$REPORT.hidden"
done <<<"${TF_VARS:-}"
cat "$REPORT" >>"${GITHUB_STEP_SUMMARY:-/dev/null}"
[[ ${PR_NUMBER:-} =~ ^[0-9]+$ ]] || exit 0
if [[ $(forge) != github ]]; then echo "::warning::no pull request comment on Forgejo: the plan is in the job summary"; exit 0; fi
repo=${GITHUB_REPOSITORY:?}

if [[ $MODE == plan ]]; then
  [[ ${HEAD_SHA:-} =~ ^[0-9a-f]{40}$ ]] || die "HEAD_SHA must be the pull request's last commit"
  id=${PLAN_ID:-}; valid_plan_id "$id" || id=
  marker=$(plan_marker "$TARGET")
  first="${marker}sha=$HEAD_SHA plan-id=$id changed=${CHANGED:-} -->"
else
  first="<!-- ci-steps:terraform-apply target=$TARGET -->"
fi
# GitHub takes up to 65536 characters.
body=$(jq -n --arg f "$first" --rawfile r "$REPORT" --arg u "$run" \
  '($r | if length > 64000 then .[0:64000] + "\n\n… cut, the rest is in the [log](" + $u + ")" else . end) as $t
  | {body: ($f + "\n" + $t)}')

existing=
if [[ $MODE == plan ]]; then
  existing=$(gh_list "/repos/$repo/issues/$PR_NUMBER/comments" | jq -r --arg m "$marker" --arg b "$COMMENT_BOT" \
    '[.[] | select(.user.login == $b and (.body | startswith($m)))] | last | .id // empty') \
    || die "can't read the comments of #$PR_NUMBER"
fi
if [[ -n $existing ]]; then
  gh_api PATCH "/repos/$repo/issues/comments/$existing" --data-binary @- >/dev/null <<<"$body" \
    || die "can't update the plan comment of $TARGET on #$PR_NUMBER"
  echo "updated the plan comment of $TARGET on #$PR_NUMBER"
elif [[ $MODE == plan ]]; then
  gh_api POST "/repos/$repo/issues/$PR_NUMBER/comments" --data-binary @- >/dev/null <<<"$body" \
    || die "can't comment the plan of $TARGET on #$PR_NUMBER"
  echo "commented the plan of $TARGET on #$PR_NUMBER"
else
  gh_api POST "/repos/$repo/issues/$PR_NUMBER/comments" --data-binary @- >/dev/null <<<"$body" \
    || echo "::warning::can't comment the apply result of $TARGET on #$PR_NUMBER"
fi
