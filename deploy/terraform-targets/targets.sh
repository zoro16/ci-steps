#!/usr/bin/env bash
# What this run of a Terraform stacks repository does, from the event:
#   pull_request       plan the targets the change affects; fmt, the driver's check, and validate the stacks that
#                      aren't planned (no cloud access)
#   push (APPLY_REF)   apply the affected targets the driver allows after a merge, each with its reviewed plan; list
#                      the ones that wait for a manual apply
#   workflow_dispatch  plan or apply (APPLY_REF, with a plan id) one target; drift for all, or one
#   schedule           drift check of every target the driver lists for it
# Outputs: command (plan | apply | drift), targets (JSON for a matrix: target, runner, region, kubectl), plan-id.
# Env: DRIVER, DRIVER_FROM_PR, APPLY_REF, PLAN_ROLE, APPLY_ROLE, DEFAULT_RUNNER, DEFAULT_REGION, FMT, and for
# workflow_dispatch INPUT_TARGET, INPUT_COMMAND, INPUT_PLAN_ID.
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/common.sh"
# shellcheck source=deploy/terraform/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/../terraform/lib.sh"

check_roles "${PLAN_ROLE:-}" "${APPLY_ROLE:-}"
[[ ${APPLY_REF:-} == refs/* ]] || die "apply-ref must be a full ref such as refs/heads/main, got '${APPLY_REF:-}'"
jq -e 'type == "array" and length > 0 and all(.[]; type == "string")' <<<"${DEFAULT_RUNNER:-}" >/dev/null 2>&1 \
  || die "runner must be a JSON array of labels, e.g. [\"ubuntu-latest\"], got '${DEFAULT_RUNNER:-}'"
resolve_driver
driver() { "$DRIVER_PATH" "$@"; }

event=${GITHUB_EVENT_NAME:-} ref=${GITHUB_REF:-} plan_id=
case $event in
  pull_request)
    command=plan
    if [[ ${FMT:-true} == true ]]; then terraform fmt -check -recursive -diff || die "run: terraform fmt -recursive"; fi
    driver check
    base=$(git rev-parse 'HEAD^1')
    targets=$(driver changed "$base" HEAD --json --for plan)
    # Into a variable first: a failing driver in < <(...) would look like nothing to validate.
    list=$(driver changed "$base" HEAD --for validate) || die "$DRIVER changed --for validate failed"
    stacks=(); [[ -z $list ]] || read_lines stacks <<<"$list"
    if (( ${#stacks[@]} )); then driver validate "${stacks[@]}"; fi ;;
  push)
    [[ $ref == "$APPLY_REF" ]] || die "a push applies only on $APPLY_REF; run this workflow on pull requests and on pushes to it"
    command=apply plan_id=reviewed
    before=$(jq -r '.before // empty' "${GITHUB_EVENT_PATH:?}")
    [[ $before =~ ^[0-9a-f]{40}$ ]] || die "the push event has no previous commit"
    targets=$(driver changed "$before" "${GITHUB_SHA:?}" --json --for merge)
    manual=$(driver changed "$before" "$GITHUB_SHA" --for manual)
    if [[ -n $manual ]]; then
      { echo "### Waiting for a manual apply"
        echo "Run this workflow by hand with command plan, read the plan, then run it with apply and the plan id."
        echo '```'; echo "$manual"; echo '```'; } >>"${GITHUB_STEP_SUMMARY:-/dev/null}"
    fi ;;
  workflow_dispatch)
    command=${INPUT_COMMAND:-plan} target=${INPUT_TARGET:-}
    case $command in plan|apply|drift) ;; *) die "command must be plan, apply or drift, got '$command'" ;; esac
    if [[ -n $target ]]; then
      valid_target "$target" || die "target must be a plain name, got '$target'"
      settings=$(driver settings "$target") || die "$DRIVER settings $target failed"
      targets=$(jq -sc . <<<"$settings") && [[ $(jq length <<<"$targets") == 1 ]] \
        || die "$DRIVER settings $target must print one JSON object, got: '${settings:-nothing}'. Is there a target $target?"
    elif [[ $command == drift ]]; then
      targets=$(driver list --json --for drift)
    else
      die "$command needs a target"
    fi
    if [[ $command == apply ]]; then
      [[ $ref == "$APPLY_REF" ]] || die "apply runs only on $APPLY_REF: start the run from it"
      if ! valid_plan_id "${INPUT_PLAN_ID:-}" || [[ $INPUT_PLAN_ID == reviewed ]]; then
        die "apply needs the plan id that a plan run of $target printed"
      fi
      plan_id=$INPUT_PLAN_ID
    fi ;;
  schedule)
    command=drift
    targets=$(driver list --json --for drift) ;;
  pull_request_target)
    die "pull_request_target runs a pull request's code with the base branch's permissions: use pull_request" ;;
  *) die "unsupported event '$event': use pull_request, push, workflow_dispatch or schedule" ;;
esac

# Every entry gets a runner (a JSON string, for runs-on: fromJSON(...)), a region and a kubectl version.
targets=$(jq -c --arg r "$DEFAULT_RUNNER" --arg g "${DEFAULT_REGION:-}" '
  if type != "array" then error("the driver must print a JSON array") else . end
  | map(if (.target | type) != "string" then error("every entry needs a target") else . end
    | .runner = (if (.runner | type) == "array" then (.runner | tojson) elif (.runner // "") != "" then .runner else $r end)
    | .region = ((.region // "") | if . == "" then $g else . end)
    | .kubectl = (.kubectl // ""))' <<<"$targets") || die "the driver's target list is not valid"
while IFS=$'\t' read -r t r g; do
  valid_target "$t" || die "the driver named a target '$t': use plain names"
  jq -e 'type == "array" and length > 0 and all(.[]; type == "string")' <<<"$r" >/dev/null 2>&1 \
    || die "$t: runner must be a JSON array of labels, got '$r'"
  [[ $g =~ ^[a-z]{2}(-[a-z]+)+-[0-9]+$ ]] || die "$t: no AWS region (the driver gives none, and so does input aws-region)"
done < <(jq -r '.[] | [.target, .runner, .region] | @tsv' <<<"$targets")

n=$(jq length <<<"$targets")
{ echo "### terraform $command: $n target$([[ $n == 1 ]] || echo s)"
  jq -r '.[] | "- `\(.target)` on \(.runner)"' <<<"$targets"; } >>"${GITHUB_STEP_SUMMARY:-/dev/null}"
echo "$command: $n target(s)"; jq -r '.[].target' <<<"$targets"
{ echo "command=$command"; echo "targets=$targets"; echo "plan-id=$plan_id"; } >>"${GITHUB_OUTPUT:?}"
