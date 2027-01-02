#!/usr/bin/env bash
# deploy/terraform and deploy/terraform-targets against a stub driver (test/fixtures/terraform-stacks/driver) and a
# stub GitHub, OIDC and STS (test/fixtures/terraform-stacks/stub.py): plan and apply roles that must differ, the
# check that AWS refuses a pull request the apply role, the targets of each event, the driver from the base branch,
# plan comments, and applying only a reviewed plan.
set -euo pipefail
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
fx=$root/test/fixtures/terraform-stacks
work=$(mktemp -d)
port=$(python3 -I -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')
python3 -I "$fx/stub.py" "$port" >"$work/stub.out" 2>&1 &
pid=$!
# shellcheck disable=SC2154 # rc is assigned inside the trap
trap 'rc=$?; kill $pid 2>/dev/null; wait $pid 2>/dev/null || true; rm -rf "$work"; exit $rc' EXIT
api=http://127.0.0.1:$port
for _ in $(seq 1 50); do curl -fsS "$api/_state" >/dev/null 2>&1 && break; sleep 0.1; done
fails=0
pass() { echo "ok: $*"; }
fail() { echo "FAIL: $*"; fails=$((fails + 1)); }
state() { curl -fsS "$api/_state" -X POST --data-binary "$1" >/dev/null; }
get() { curl -fsS "$api/_state" | jq -r "$1"; }

# A repository on main, a pull request that changes the driver and adds another, and the pull request's merge commit.
repo=$work/repo
mkdir -p "$repo/scripts" "$repo/stub" "$work/bin" "$work/rt"
g() { git -C "$repo" -c user.name=test -c user.email=test@example.invalid -c commit.gpgsign=false "$@"; }
g init -q -b main
cp "$fx/driver" "$repo/scripts/tf" && chmod +x "$repo/scripts/tf"
cat >"$repo/stub/targets.json" <<'EOF'
{"plan": [{"target": "apps/web/service/staging", "runner": "[\"self-hosted\",\"runner-a\"]", "region": "eu-central-1", "kubectl": ""},
          {"target": "platform/aws/dns/shared", "runner": ["self-hosted", "runner-b"]}],
 "validate": [{"target": "apps/web/dr/production"}],
 "merge": [{"target": "apps/web/service/staging", "region": "eu-central-1"}],
 "manual": [{"target": "apps/web/service/production"}],
 "drift": [{"target": "apps/web/service/production", "region": "eu-central-1"}]}
EOF
echo "true abc123" >"$repo/stub/plan"
g add -A && g commit -qm base
main1=$(g rev-parse HEAD)
g switch -qc change
sed 's/^VERSION=base$/VERSION=pr/' "$repo/scripts/tf" >"$work/tf" && cat "$work/tf" >"$repo/scripts/tf"
cp "$repo/scripts/tf" "$repo/scripts/new-tf"
g add -A && g commit -qm change
head=$(g rev-parse HEAD)
g switch -q --detach main
g merge -q --no-ff -m "Merge pull request #7" change
merge=$(g rev-parse HEAD)
echo "{\"before\": \"$main1\"}" >"$work/push.json"

# terraform: only fmt is used; FMT_RC sets its exit status.
# shellcheck disable=SC2016 # the stub's own variables
printf '#!/usr/bin/env bash\necho "terraform $*" >>"$CALLS"; exit "${FMT_RC:-0}"\n' >"$work/bin/terraform"
chmod +x "$work/bin/terraform"
export PATH="$work/bin:$PATH" CALLS=$work/calls
P=arn:aws:iam::111111111111:role/terraform-plan A=arn:aws:iam::111111111111:role/terraform-apply
T=apps/web/service/staging
base_env=(GITHUB_REPOSITORY=o/r "GITHUB_API_URL=$api" GH_TOKEN=test-token GITHUB_RUN_ID=42 GITHUB_RUN_ATTEMPT=1
  GITHUB_SERVER_URL=https://github.example "RUNNER_TEMP=$work/rt" "GITHUB_OUTPUT=$work/out" "GITHUB_STEP_SUMMARY=$work/summary"
  "GITHUB_ENV=$work/env" "GITHUB_PATH=$work/path" CI_STEPS_NO_JQ_FETCH=1 "ACTIONS_ID_TOKEN_REQUEST_URL=$api/oidc?api-version=2.0"
  ACTIONS_ID_TOKEN_REQUEST_TOKEN=req-token "AWS_ENDPOINT_URL_STS=$api/sts" "GITHUB_EVENT_PATH=$work/push.json"
  "PLAN_ROLE=$P" "APPLY_ROLE=$A" APPLY_REF=refs/heads/main DRIVER=scripts/tf "TARGET=$T")
pr_env=(GITHUB_EVENT_NAME=pull_request GITHUB_REF=refs/pull/7/merge)
main_env=(GITHUB_EVENT_NAME=push GITHUB_REF=refs/heads/main "GITHUB_SHA=$merge")
# step SCRIPT NAME=VALUE...: run deploy/SCRIPT in the repository; its log in $work/log, its outputs with o NAME.
step() {
  local s=$1; shift
  : >"$work/out"; : >"$work/summary"; : >"$CALLS"
  (cd "$repo" && env "${base_env[@]}" "$@" "$root/deploy/$s") >"$work/log" 2>&1
}
o() { sed -n "s/^$1=//p" "$work/out" | tail -1; }
ok() { local d=$1; shift; if step "$@"; then pass "$d"; else fail "$d: $(tail -3 "$work/log")"; fi; }
no() {  # description, pattern the log must have, then as for sh
  local d=$1 pat=$2; shift 2
  if step "$@"; then fail "$d: succeeded"; elif grep -qE "$pat" "$work/log"; then pass "$d"; else fail "$d: $(tail -3 "$work/log")"; fi
}

echo "== roles"
no "the same role for plan and apply fails" 'same role' terraform/roles.sh COMMAND=plan "${pr_env[@]}" "APPLY_ROLE=$P"
no "the same role in other letters fails (IAM names ignore case)" 'same role' terraform/roles.sh COMMAND=plan "${pr_env[@]}" \
  APPLY_ROLE=arn:aws:iam::111111111111:role/Terraform-Plan
no "the same role with a path fails (names are unique per account)" 'same role' terraform/roles.sh COMMAND=apply "${main_env[@]}" \
  PLAN_ID=abc123 APPLY_ROLE=arn:aws:iam::111111111111:role/ci/terraform-plan
no "a role that isn't an IAM role ARN fails" 'not an IAM role ARN' terraform/roles.sh COMMAND=plan "${pr_env[@]}" PLAN_ROLE=terraform-plan
if step terraform/roles.sh COMMAND=apply "${main_env[@]}" PLAN_ID=reviewed APPLY_ROLE=arn:aws:iam::222222222222:role/terraform-plan \
  && [[ $(o role) == arn:aws:iam::222222222222:role/terraform-plan ]]; then
  pass "a role of the same name in another account is another role"; else fail "other account: $(tail -2 "$work/log")"; fi
if step terraform/roles.sh COMMAND=plan "${pr_env[@]}" && [[ $(o role) == "$P" && $(o canary) == true && $(o session) == ci-steps-plan-42-1 && -f $(o report) ]]; then
  pass "a pull request plans with plan-role and must prove apply-role refuses it"; else fail "plan role: $(cat "$work/out")"; fi
if step terraform/roles.sh COMMAND=drift GITHUB_EVENT_NAME=schedule GITHUB_REF=refs/heads/main && [[ $(o role) == "$P" && $(o canary) == false ]]; then
  pass "drift on main plans with plan-role (main may assume apply-role, nothing to prove)"; else fail "drift role: $(cat "$work/out")"; fi
if step terraform/roles.sh COMMAND=plan GITHUB_EVENT_NAME=workflow_dispatch GITHUB_REF=refs/heads/feature && [[ $(o canary) == true ]]; then
  pass "a plan on another branch must prove apply-role refuses it too"; else fail "branch canary: $(cat "$work/out")"; fi
if step terraform/roles.sh COMMAND=apply "${main_env[@]}" PLAN_ID=reviewed && [[ $(o role) == "$A" && $(o canary) == false ]]; then
  pass "apply on main uses apply-role"; else fail "apply role: $(cat "$work/out")"; fi
no "a pull request never applies" 'never applies' terraform/roles.sh COMMAND=apply "${pr_env[@]}" PLAN_ID=abc123
no "apply off main fails" 'only on refs/heads/main' terraform/roles.sh COMMAND=apply GITHUB_EVENT_NAME=workflow_dispatch \
  GITHUB_REF=refs/heads/feature PLAN_ID=abc123
no "apply without a plan id fails" 'needs plan-id' terraform/roles.sh COMMAND=apply "${main_env[@]}"
no "apply with an option for a plan id fails" 'needs plan-id' terraform/roles.sh COMMAND=apply "${main_env[@]}" PLAN_ID=--yes
no "apply without apply-role fails" 'needs apply-role' terraform/roles.sh COMMAND=apply "${main_env[@]}" PLAN_ID=abc123 APPLY_ROLE=
no "pull_request_target is refused" 'use pull_request' terraform/roles.sh COMMAND=plan GITHUB_EVENT_NAME=pull_request_target GITHUB_REF=refs/heads/main
no "a target that looks like an option is refused" 'plain name' terraform/roles.sh COMMAND=plan "${pr_env[@]}" TARGET=--destroy

echo "== apply-role refuses pull requests"
canary=(terraform/canary.sh REGION=eu-central-1 AUDIENCE=sts.amazonaws.com AUTH_RETRY_DELAY=0 "${pr_env[@]}")
state '{"open_roles": [], "sts_calls": []}'
if step "${canary[@]}" && grep -q 'apply-role refuses this pull_request run' "$work/log" \
  && [[ $(get '.sts_calls[-1] | [.Action, .RoleArn, (.WebIdentityToken | test("payload-for-sts.amazonaws.com"))] | join(" ")') == "AssumeRoleWithWebIdentity $A true" ]]; then
  pass "STS refuses apply-role this run's OIDC token: the plan goes on"; else fail "canary denied: $(tail -2 "$work/log")"; fi
state "{\"open_roles\": [\"$A\"]}"
if step "${canary[@]}"; then fail "an apply role that trusts pull requests passed"
elif grep -q 'accepted the OIDC token of this pull_request run' "$work/log" && ! grep -v '^::add-mask::' "$work/log" | grep -E 'do-not-print|ASIASECRETKEY' >/dev/null; then
  pass "an apply role that trusts pull requests fails the run, and its credentials aren't printed"; else fail "canary open: $(tail -2 "$work/log")"; fi
if step "${canary[@]}" APPLY_ROLE=arn:aws:iam::111111111111:role/broken && grep -q '::warning::could not check' "$work/log"; then
  pass "an STS error is a warning, not a pass or a failure"; else fail "canary error: $(tail -2 "$work/log")"; fi
state '{"open_roles": []}'

echo "== targets"
if step terraform-targets/targets.sh "${pr_env[@]}" DEFAULT_RUNNER='["ubuntu-latest"]' DEFAULT_REGION=eu-west-1 \
  && [[ $(o command) == plan && $(o plan-id) == '' ]] \
  && [[ $(o targets | jq -c '[.[] | [.target, .runner, .region]]') == '[["apps/web/service/staging","[\"self-hosted\",\"runner-a\"]","eu-central-1"],["platform/aws/dns/shared","[\"self-hosted\",\"runner-b\"]","eu-west-1"]]' ]] \
  && grep -q '^terraform fmt -check -recursive -diff$' "$CALLS" && grep -q '^base check$' "$CALLS" \
  && grep -q '^base validate apps/web/dr/production$' "$CALLS" && ! grep -q '^pr ' "$CALLS"; then
  pass "pull request: fmt, check, validate, the targets to plan (runner as a JSON string, default region), base branch driver"
else fail "pull request targets: $(tail -3 "$work/log"); $(cat "$work/out"); $(cat "$CALLS")"; fi
if step terraform-targets/targets.sh "${pr_env[@]}" DEFAULT_RUNNER='["ubuntu-latest"]' DEFAULT_REGION=eu-west-1 DRIVER_FROM_PR=true \
  && grep -q '^pr check$' "$CALLS" && ! grep -q '^base ' "$CALLS"; then
  pass "driver-from-pr: true runs the pull request's driver"; else fail "driver-from-pr: $(cat "$CALLS")"; fi
no "a driver that isn't on the base branch yet fails on pull requests" 'not on the base branch' terraform-targets/targets.sh \
  "${pr_env[@]}" DEFAULT_RUNNER='["ubuntu-latest"]' DEFAULT_REGION=eu-west-1 DRIVER=scripts/new-tf
no "unformatted files fail" 'terraform fmt' terraform-targets/targets.sh "${pr_env[@]}" DEFAULT_RUNNER='["x"]' DEFAULT_REGION=eu-west-1 FMT_RC=3
for j in plan validate; do
  echo "$j" >"$repo/stub/changed-fails"
  no "a driver that can't list what to $j fails" "cannot list $j" terraform-targets/targets.sh "${pr_env[@]}" DEFAULT_RUNNER='["x"]' DEFAULT_REGION=eu-west-1
done
rm "$repo/stub/changed-fails"
no "the same roles fail before anything runs" 'same role' terraform-targets/targets.sh "${pr_env[@]}" DEFAULT_RUNNER='["x"]' "APPLY_ROLE=$P"
no "a target without a region fails" 'no AWS region' terraform-targets/targets.sh "${pr_env[@]}" DEFAULT_RUNNER='["x"]' DEFAULT_REGION=
if step terraform-targets/targets.sh "${main_env[@]}" DEFAULT_RUNNER='["ubuntu-latest"]' && [[ $(o command) == apply && $(o plan-id) == reviewed ]] \
  && [[ $(o targets | jq -c '[.[] | [.target, .runner]]') == '[["apps/web/service/staging","[\"ubuntu-latest\"]"]]' ]] \
  && grep -q "^pr changed $main1 $merge --json --for merge$" "$CALLS" && grep -q 'apps/web/service/production' "$work/summary"; then
  pass "push to main: the merge targets, each with its reviewed plan; the manual ones listed"; else fail "push targets: $(tail -2 "$work/log"); $(cat "$work/out")"; fi
no "a push elsewhere doesn't apply" 'applies only on refs/heads/main' terraform-targets/targets.sh GITHUB_EVENT_NAME=push \
  GITHUB_REF=refs/heads/feature "GITHUB_SHA=$merge" DEFAULT_RUNNER='["x"]'
d=(terraform-targets/targets.sh GITHUB_EVENT_NAME=workflow_dispatch DEFAULT_RUNNER='["ubuntu-latest"]')
if step "${d[@]}" GITHUB_REF=refs/heads/feature INPUT_COMMAND=plan INPUT_TARGET=apps/web/service/production \
  && [[ $(o targets | jq -c '.[0] | [.target, .runner, .region]') == '["apps/web/service/production","[\"self-hosted\",\"runner-b\"]","eu-west-1"]' ]]; then
  pass "workflow_dispatch plan: one target, with its settings"; else fail "dispatch plan: $(tail -2 "$work/log")"; fi
no "a target the driver says nothing about fails" 'must print one JSON object, got: .nothing' "${d[@]}" GITHUB_REF=refs/heads/main INPUT_COMMAND=apply \
  INPUT_TARGET=unknown/target INPUT_PLAN_ID=abc123
no "workflow_dispatch apply off main fails" 'only on refs/heads/main' "${d[@]}" GITHUB_REF=refs/heads/feature INPUT_COMMAND=apply \
  INPUT_TARGET=apps/web/service/production INPUT_PLAN_ID=abc123
no "workflow_dispatch apply without a plan id fails" 'needs the plan id' "${d[@]}" GITHUB_REF=refs/heads/main INPUT_COMMAND=apply \
  INPUT_TARGET=apps/web/service/production
no "workflow_dispatch apply can't ask for the merged pull request's plan" 'needs the plan id' "${d[@]}" GITHUB_REF=refs/heads/main \
  INPUT_COMMAND=apply INPUT_TARGET=apps/web/service/production INPUT_PLAN_ID=reviewed
if step "${d[@]}" GITHUB_REF=refs/heads/main INPUT_COMMAND=apply INPUT_TARGET=apps/web/service/production INPUT_PLAN_ID=abc123 \
  && [[ $(o command) == apply && $(o plan-id) == abc123 ]]; then
  pass "workflow_dispatch apply on main: the given plan id"; else fail "dispatch apply: $(tail -2 "$work/log")"; fi
if step "${d[@]}" GITHUB_REF=refs/heads/main INPUT_COMMAND=drift && [[ $(o command) == drift && $(o targets | jq -r '.[0].target') == apps/web/service/production ]] \
  && step terraform-targets/targets.sh GITHUB_EVENT_NAME=schedule GITHUB_REF=refs/heads/main DEFAULT_RUNNER='["x"]' && [[ $(o command) == drift ]]; then
  pass "drift: by hand and on schedule"; else fail "drift: $(tail -2 "$work/log")"; fi
cp "$repo/stub/targets.json" "$work/targets.json"
echo '{"plan": [{"target": "--destroy", "region": "eu-west-1"}]}' >"$repo/stub/targets.json"
no "a target name from the driver that looks like an option is refused" 'use plain names' terraform-targets/targets.sh "${pr_env[@]}" \
  DEFAULT_RUNNER='["x"]' DRIVER_FROM_PR=true
cp "$work/targets.json" "$repo/stub/targets.json"

echo "== plan and apply"
run=(terraform/run.sh "${pr_env[@]}" REPORT="$work/report.md")
if step "${run[@]}" COMMAND=plan TERRAFORM_ARGS='-parallelism=5' TF_VARS='TF_VAR_secret=s3cr3t' \
  && [[ $(o changed) == true && $(o plan-id) == abc123 ]] && grep -q '^summary<<ci_steps_' "$work/out" \
  && grep -q "^base plan $T --report $work/report.md -- -lock=false -parallelism=5 -no-color$" "$CALLS" \
  && grep -q '^env TF_VAR_secret=s3cr3t ' "$CALLS" && grep -q '::add-mask::s3cr3t' "$work/log" && ! grep -q s3cr3t "$work/env" 2>/dev/null; then
  pass "plan: no state lock, extra args, TF_VAR_ values masked and only for the driver, outputs changed and plan-id"
else fail "plan: $(tail -3 "$work/log"); $(cat "$work/out"); $(cat "$CALLS")"; fi
if grep -qx 'files env=/dev/null path=/dev/null summary=/dev/null' "$CALLS"; then pass "the driver gets none of the files that change later steps"; else fail "runner files: $(grep '^files' "$CALLS")"; fi
touch "$repo/stub/late-failure"
if step "${run[@]}" COMMAND=plan; then fail "a plan that failed late passed"
elif [[ $(o plan-id) == '' ]]; then pass "a plan that fails after it wrote its id has no id"; else fail "failed plan: plan-id=$(o plan-id)"; fi
rm "$repo/stub/late-failure"
no "tf-vars that aren't TF_VAR_ fail" 'TF_VAR_<name>=<value>' "${run[@]}" COMMAND=plan TF_VARS='BASH_ENV=/tmp/x'
no "drift with changes fails" 'differs from the code' "${run[@]}" COMMAND=drift GITHUB_EVENT_NAME=schedule GITHUB_REF=refs/heads/main
echo "false e3b0c4" >"$repo/stub/plan"
ok "drift without changes passes" "${run[@]}" COMMAND=drift GITHUB_EVENT_NAME=schedule GITHUB_REF=refs/heads/main
echo "true abc123" >"$repo/stub/plan"
if step terraform/run.sh "${main_env[@]}" REPORT="$work/report.md" COMMAND=apply PLAN_ID=abc123 \
  && grep -q "^pr apply $T --plan-id abc123 --report $work/report.md -- -lock-timeout=10m -no-color$" "$CALLS"; then
  pass "apply: the reviewed plan id, under the state lock"; else fail "apply: $(tail -3 "$work/log"); $(cat "$CALLS")"; fi
if step terraform/run.sh "${main_env[@]}" REPORT="$work/report.md" COMMAND=apply PLAN_ID=old999; then fail "a changed plan was applied"
elif grep -q 'not the reviewed one' "$work/log" && [[ $(o plan-id) == abc123 ]]; then
  pass "apply: a plan that isn't the reviewed one is refused (and its new id shown)"; else fail "apply mismatch: $(tail -3 "$work/log")"; fi
echo "error x" >"$repo/stub/plan"
no "a driver that fails fails the step" 'failed \(exit 3\)' terraform/run.sh "${main_env[@]}" REPORT="$work/report.md" COMMAND=apply PLAN_ID=abc123
echo "true abc123" >"$repo/stub/plan"
chmod -x "$repo/scripts/tf"
no "a driver that isn't executable is named" 'not executable' terraform/run.sh "${main_env[@]}" REPORT="$work/report.md" COMMAND=apply PLAN_ID=abc123
chmod +x "$repo/scripts/tf"

# A cancel (the time limit does the same; its shortest is 30 seconds): Terraform (here a script of that name, started by the driver) gets one interrupt, and the
# driver ends by itself.
cp "$repo/scripts/tf" "$work/tf.keep"
printf '#!/bin/sh\n"%s/terraform"; echo "driver rc $?" >>"%s/stopped"; exit 4\n' "$work" "$work" >"$repo/scripts/tf"
cat >"$work/terraform" <<'FAKE'
#!/usr/bin/env bash
d=$(dirname "$0") n=0
trap 'n=$((n + 1))' INT
echo up >"$d/up"
for _ in $(seq 600); do
  sleep 0.1
  if ((n > 0)); then sleep 1.5; echo "interrupts $n, lock released" >>"$d/stopped"; exit 1; fi
done
FAKE
chmod +x "$work/terraform"
stopped() { # TIME_LIMIT, then "cancel" for the INT GitHub sends to the step's process
  rm -f "$work/up" "$work/stopped"
  # python3: a background job of a script starts with INT ignored, and no shell can undo that for its children.
  : >"$work/out"; : >"$CALLS"
  (cd "$repo" && exec env "${base_env[@]}" "${main_env[@]}" REPORT="$work/report.md" COMMAND=apply PLAN_ID=abc123 TIME_LIMIT="$1" \
    python3 -I -c 'import os, signal, sys; signal.signal(signal.SIGINT, signal.SIG_DFL); os.execv(sys.argv[1], sys.argv[1:])' "$root/deploy/terraform/run.sh") >"$work/log" 2>&1 & local job=$!
  if [[ ${2:-} == cancel ]]; then
    for _ in $(seq 50); do [[ ! -f $work/up ]] || break; sleep 0.1; done
    kill -INT "$job"
  fi
  ! wait "$job" && [[ $(cat "$work/stopped" 2>/dev/null) == 'interrupts 1, lock released'* ]] && grep -q '^::warning title=Terraform stopped::' "$work/log"
}
if stopped 60 cancel && grep -q 'the job was cancelled' "$work/log"; then pass "a cancelled apply: Terraform is asked once, and releases the lock"; else fail "cancel: $(cat "$work/stopped" "$work/log" 2>&1 | tail -5)"; fi
cp "$work/tf.keep" "$repo/scripts/tf"

echo "== plan comments and reviewed plans"
pr7="{\"number\": 7, \"merged_at\": \"2026-12-27T10:00:00Z\", \"merge_commit_sha\": \"$merge\", \"head\": {\"sha\": \"$head\", \"ref\": \"change/it\", \"repo\": {\"full_name\": \"o/r\"}}, \"base\": {\"ref\": \"main\"}, \"user\": {\"login\": \"alice\"}}"
commit() { printf '{"sha": "%s", "author": {"login": "%s"}, "committer": {"login": "%s"}}' "$@"; }
pushed() { printf '{"after": "%s", "activity_type": "push", "actor": {"login": "%s"}}' "$@"; }
# work_of COMMITS PUSHES: who wrote and who pushed pull request 7.
work_of() { state "{\"commits\": {\"7\": [$1]}, \"activity\": {\"refs/heads/change/it\": [$2]}}"; }
work_of "$(commit "$head" alice web-flow)" "$(pushed "$head" alice)"
state '{"permissions": {"alice": "admin", "bob": "write", "carol": "write", "reader": "read"}}'
review() { printf '{"user": {"login": "%s"}, "state": "%s", "commit_id": "%s", "author_association": "%s", "submitted_at": "%s"}' "$@"; }
approved=$(review bob APPROVED "$head" MEMBER 2026-12-27T09:00:00Z)
state "{\"pulls\": {\"7\": $pr7}, \"reviews\": {\"7\": [$approved]}, \"comments\": {\"7\": []}}"
c=(terraform/comment.sh "${pr_env[@]}" MODE=plan PR_NUMBER=7 "HEAD_SHA=$head" REPORT="$work/report.md")
printf 'plan text\n' >"$work/report.md"
if step "${c[@]}" PLAN_ID=abc123 CHANGED=true && step "${c[@]}" PLAN_ID=def456 CHANGED=true \
  && [[ $(get '.comments["7"] | length') == 1 ]] \
  && [[ $(get '.comments["7"][0].body | split("\n")[0]') == "<!-- ci-steps:terraform target=$T sha=$head plan-id=def456 changed=true -->" ]]; then
  pass "one plan comment per target, updated by the next plan, recording the commit and the plan id"
else fail "plan comment: $(tail -2 "$work/log"); $(get '.comments')"; fi
r=(terraform/reviewed.sh "${main_env[@]}")
if step "${r[@]}" && [[ $(o plan-id) == def456 && $(o pr-number) == 7 ]]; then
  pass "reviewed: the plan id of the merged pull request's last plan"; else fail "reviewed: $(tail -3 "$work/log")"; fi
no "a commit that isn't a pull request's merge applies nothing" 'not the merge of a pull request' "${r[@]}" GITHUB_SHA="$main1"
state "{\"reviews\": {\"7\": [$(review alice APPROVED "$head" OWNER 2026-12-27T09:00:00Z)]}}"
no "the author's own approval doesn't count" 'no approval of its last commit' "${r[@]}"
state "{\"reviews\": {\"7\": [$(review bob APPROVED "$main1" MEMBER 2026-12-27T09:00:00Z)]}}"
no "an approval of an older commit doesn't count" 'no approval of its last commit' "${r[@]}"
state "{\"reviews\": {\"7\": [$(review reader APPROVED "$head" MEMBER 2026-12-27T09:00:00Z)]}}"
no "an approval by a member of the organization who can only read doesn't count" "reader doesn't count: no write access" "${r[@]}"
state "{\"reviews\": {\"7\": [$(review stranger APPROVED "$head" MEMBER 2026-12-27T09:00:00Z)]}}"
no "an approval by someone GitHub knows no permission of doesn't count" 'no approval of its last commit' "${r[@]}"
state "{\"reviews\": {\"7\": [$approved]}}"
work_of "$(commit "$main1" alice web-flow), $(commit "$head" alice web-flow)" "$(pushed "$head" alice), $(pushed "$main1" bob)"
no "someone who pushed a commit can't approve it, whoever git says wrote it" "bob doesn't count: they wrote or pushed" "${r[@]}"
work_of "$(commit "$main1" bob web-flow), $(commit "$head" alice web-flow)" "$(pushed "$head" alice)"
no "someone who wrote a commit can't approve it, whoever pushed it" "bob doesn't count: they wrote or pushed" "${r[@]}"
state "{\"reviews\": {\"7\": [$approved, $(review carol APPROVED "$head" NONE 2026-12-27T09:10:00Z)]}}"
if step "${r[@]}" && grep -q '^approved by carol$' "$work/log"; then pass "another reviewer with write access still counts"; else fail "carol: $(tail -3 "$work/log")"; fi
state "{\"reviews\": {\"7\": [$approved]}}"
work_of "$(commit "$head" alice web-flow)" "$(pushed "$main1" alice)"
no "a last commit without a record of who pushed it applies nothing" 'no record of who pushed' "${r[@]}"
work_of "$(commit "$head" alice web-flow)" "$(pushed "$head" alice), $(pushed "$main1" bob)"
if step "${r[@]}" && grep -q '^approved by bob$' "$work/log"; then pass "an earlier push to a branch of the same name doesn't count against a reviewer"
else fail "branch reused: $(tail -3 "$work/log")"; fi
work_of "$(commit "$head" alice web-flow)" "$(pushed "$head" alice)"
state "{\"pulls\": {\"7\": $(jq -c '.head.repo.full_name = "mallory/r"' <<<"$pr7")}}"
no "a pull request from a fork applies nothing" 'comes from mallory/r' "${r[@]}"
state "{\"pulls\": {\"7\": $(jq -c '.base.ref = "scratch"' <<<"$pr7")}}"
no "a pull request merged into another branch applies nothing" 'was merged into scratch, not into main' "${r[@]}"
state "{\"pulls\": {\"7\": $pr7}}"
state "{\"reviews\": {\"7\": [$approved, $(review bob CHANGES_REQUESTED "$head" MEMBER 2026-12-27T09:30:00Z)]}}"
no "changes requested after an approval apply nothing" 'changes requested by bob' "${r[@]}"
state "{\"reviews\": {\"7\": [$approved, $(review bob DISMISSED "$head" MEMBER 2026-12-27T09:30:00Z)]}}"
no "a dismissed approval doesn't count" 'no approval of its last commit' "${r[@]}"
state "{\"reviews\": {\"7\": [$approved]}}"
fake="{\"id\": 99, \"user\": {\"login\": \"mallory\"}, \"body\": \"<!-- ci-steps:terraform target=$T sha=$head plan-id=evil00 changed=true -->\", \"updated_at\": \"2026-12-27T11:00:00Z\"}"
state "{\"comments\": {\"7\": [$fake]}}"
no "a plan comment written by a person is ignored" 'has no plan of' "${r[@]}"
bot() { printf '{"id": %s, "user": {"login": "github-actions[bot]"}, "body": "<!-- ci-steps:terraform target=%s sha=%s plan-id=%s changed=true -->\\nplan", "updated_at": "2026-12-27T10:00:00Z"}' "$@"; }
state "{\"comments\": {\"7\": [$(bot 5 "$T" "$main1" abc123)]}}"
no "a plan of an older commit of the pull request applies nothing" 'is of commit' "${r[@]}"
state "{\"comments\": {\"7\": [$(bot 5 "$T" "$head" '')]}}"
no "a failed last plan applies nothing" 'last plan of .* failed' "${r[@]}"
many=$(for i in $(seq 1 150); do printf '{"id": %s, "user": {"login": "bob"}, "body": "lgtm", "updated_at": "2026-12-27T08:00:00Z"},' "$((100 + i))"; done)
state "{\"comments\": {\"7\": [$many $(bot 5 "$T" "$head" abc123)]}}"
if step "${r[@]}" && [[ $(o plan-id) == abc123 ]]; then pass "the plan comment is found past the first page"; else fail "paging: $(tail -2 "$work/log")"; fi
# macOS's curl can exit 0 with --retry after a refused connection: only the status, 000, tells.
mkdir -p "$work/badcurl"
# shellcheck disable=SC2016 # the fake's own variables
printf '#!/bin/sh\nfor a; do [ "$a" != -w ] || printf 000; done\nexit 0\n' >"$work/badcurl/curl" && chmod +x "$work/badcurl/curl"
no "a plan comment that never arrived fails, though curl exits 0" "can't read the comments of #7" "${c[@]}" "PATH=$work/badcurl:$PATH"
if step terraform/comment.sh "${main_env[@]}" MODE=apply PR_NUMBER=7 REPORT="$work/report.md" "PATH=$work/badcurl:$PATH" \
  && grep -q "::warning::can't comment the apply result" "$work/log"; then pass "an apply comment that never arrived warns, though curl exits 0"
else fail "apply comment with a silent curl failure: $(tail -3 "$work/log")"; fi
if step terraform/comment.sh "${main_env[@]}" MODE=apply PR_NUMBER=7 REPORT="$work/report.md" \
  && [[ $(get '.comments["7"] | map(select(.body | startswith("<!-- ci-steps:terraform-apply target="))) | length') == 1 ]]; then
  pass "apply: its result is a new comment on the merged pull request"; else fail "apply comment: $(tail -2 "$work/log")"; fi
# A variable that isn't marked sensitive is in the plan: its value must reach neither the comment nor the summary.
printf 'url = "s3cr3t-hook/%%"\njson = "{\\"k\\":\\"v\\"}"\nregion = "true" 42\npin = "86753091"\n' >"$work/secret.md"; : >"$work/summary"
if step terraform/comment.sh "${main_env[@]}" MODE=apply PR_NUMBER=7 REPORT="$work/secret.md" TF_VARS='TF_VAR_url=s3cr3t-hook/%
TF_VAR_json={"k":"v"}
TF_VAR_on=true
TF_VAR_pin=86753091
TF_VAR_n=42' && got=$(get '.comments["7"] | last | .body') && [[ $got == *'url = "***"'*'json = "***"'*'region = "true" 42'*'pin = "***"'* ]] && grep -qF 'url = "***"' "$work/summary" && ! grep -q s3cr3t "$work/summary"; then
  pass "the values of tf-vars are in neither the comment nor the summary"; else fail "tf-vars shown: ${got:-} $(cat "$work/summary" "$work/log")"; fi
: >"$work/empty.md"
if step terraform/comment.sh "${main_env[@]}" MODE=apply REPORT="$work/empty.md" && grep -q 'terraform failed, see the \[log\](https://github.example/o/r/actions/runs/42)' "$work/summary"; then
  pass "a run without a report says so in the summary"; else fail "no report: $(cat "$work/summary")"; fi

echo
if (( fails )); then echo "$fails check(s) failed"; exit 1; fi
echo "all terraform-stacks checks passed"
