#!/usr/bin/env bash
# Run the driver for one target. plan and drift: `DRIVER plan TARGET --report FILE -- -lock=false ARGS` (no state
# lock, so the plan role needs only read access to the state); drift fails when the plan isn't empty. apply:
# `DRIVER apply TARGET --plan-id ID --report FILE -- -lock-timeout=10m ARGS`, which plans again under the lock and
# applies only if the plan id is still ID. The driver writes changed, summary and plan_id (one line each) to
# GITHUB_OUTPUT; they become this step's changed, summary and plan-id.
# Env: TARGET, COMMAND, PLAN_ID, REPORT, DRIVER, DRIVER_FROM_PR, TERRAFORM_ARGS, TF_VARS (TF_VAR_<name>=<value> lines),
# TIME_LIMIT (minutes the job may take).
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/common.sh"
# shellcheck source=deploy/terraform/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

: "${TARGET:?}" "${COMMAND:?}" "${REPORT:?}"
resolve_driver

# Values for Terraform variables reach the driver's environment only, not later steps.
while IFS= read -r line; do
  [[ -n $line ]] || continue
  name=${line%%=*}
  [[ $line == *=* && $name =~ ^TF_VAR_[A-Za-z0-9_]+$ ]] || die "tf-vars: each line must be TF_VAR_<name>=<value>"
  mask "${line#*=}"
  export "$name=${line#*=}"
done <<<"${TF_VARS:-}"

read -ra extra <<<"${TERRAFORM_ARGS:-}"
case $COMMAND in
  plan|drift) args=(plan "$TARGET" --report "$REPORT" -- -lock=false) ;;
  apply)
    valid_plan_id "${PLAN_ID:-}" || die "apply needs the reviewed plan id"
    args=(apply "$TARGET" --plan-id "$PLAN_ID" --report "$REPORT" -- -lock-timeout=10m) ;;
  *) die "command must be plan, drift or apply" ;;
esac
args+=(${extra[@]+"${extra[@]}"} -no-color)

out=$(mktemp)
echo "+ ${DRIVER:?} ${args[*]}"
set +e
# When the job is cancelled, GitHub signals this script only, and at its time limit it kills everything 10 seconds later:
# Terraform would leave the state locked, and what it is creating out of the state. So the driver runs in a process group
# of its own (set -m), and Terraform gets the one interrupt that makes it finish what it is doing and release the lock.
asked=''
stop() {
  [[ -z $asked ]] || return 0  # a second interrupt would make Terraform quit at once
  asked=1
  echo "::warning title=Terraform stopped::$1: asking Terraform to stop and release the state lock. If the lock stays: README, \"Terraform stacks\"."
  local pids
  pids=$(pgrep -g "$driver" -x 'terraform|tofu' 2>/dev/null | tr '\n' ' ') || pids=''
  # shellcheck disable=SC2086 # several process ids
  kill -INT ${pids:-"-$driver"} 2>/dev/null
}
# Five minutes before the job's limit, or at half of a short one.
limit=0; if [[ ${TIME_LIMIT:=0} =~ ^[0-9]+$ ]] && ((TIME_LIMIT > 0)); then limit=$((TIME_LIMIT > 10 ? (TIME_LIMIT - 5) * 60 : TIME_LIMIT * 30)); fi
# The plan runs the pull request's code (providers, external data sources): it gets none of the files that change the
# steps after this one (/dev/null, so that a driver that writes a summary still works). That is no isolation, the job is
# the same: README, "Terraform stacks".
set -m
env GITHUB_ENV=/dev/null GITHUB_PATH=/dev/null GITHUB_STEP_SUMMARY=/dev/null GITHUB_STATE=/dev/null GITHUB_OUTPUT="$out" "$DRIVER_PATH" "${args[@]}" &
driver=$!
set +m
trap 'stop "the job was cancelled"' INT TERM
start=$SECONDS
while kill -0 "$driver" 2>/dev/null; do
  sleep 1
  ((limit == 0 || SECONDS - start < limit)) || stop "$((limit / 60)) minutes have passed and the job's limit is near"
done
wait "$driver"
rc=$?
trap - INT TERM
set -e
value() { sed -n "s/^$1=//p" "$out" | tail -1; }
changed=$(value changed) summary=$(value summary) id=$(value plan_id)
rm -f "$out"
# No id of a failed plan: it would go into the comment and count as reviewed. A refused apply shows the new plan's id.
if ! valid_plan_id "$id" || [[ $COMMAND != apply && $rc != 0 ]]; then id=; fi
[[ $changed == true || $changed == false ]] || changed=
{ echo "changed=$changed"; echo "plan-id=$id"; } >>"${GITHUB_OUTPUT:?}"
d="ci_steps_$(head -c 16 /dev/urandom | od -An -tx1 | tr -d ' \n')"
printf 'summary<<%s\n%s\n%s\n' "$d" "$summary" "$d" >>"$GITHUB_OUTPUT"

(( rc == 0 )) || die "$DRIVER $COMMAND $TARGET failed (exit $rc)"
[[ -n $changed ]] || die "$DRIVER wrote no changed=true|false to GITHUB_OUTPUT"
if [[ $COMMAND == drift && $changed == true ]]; then die "$TARGET differs from the code: $summary"; fi
echo "$TARGET: ${summary:-no changes}${id:+ (plan $id)}"
