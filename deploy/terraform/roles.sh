#!/usr/bin/env bash
# Check the inputs and pick the role for COMMAND: plan and drift use PLAN_ROLE, apply uses APPLY_ROLE, and the two
# must be different roles. apply runs only on APPLY_REF, never for a pull request, and only with a plan id.
# Outputs: role, session (CloudTrail session name), report (file for the driver's Markdown report), canary (true when
# this run must prove that APPLY_ROLE refuses it: any run that can't apply and knows the apply role).
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/common.sh"
# shellcheck source=deploy/terraform/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

valid_target "${TARGET:-}" || die "target must be a plain name such as apps/web/service/production, got '${TARGET:-}'"
case ${COMMAND:-} in plan|drift|apply) ;; *) die "command must be plan, drift or apply, got '${COMMAND:-}'" ;; esac
check_roles "${PLAN_ROLE:-}" "${APPLY_ROLE:-}"
[[ ${APPLY_REF:-} == refs/* ]] || die "apply-ref must be a full ref such as refs/heads/main, got '${APPLY_REF:-}'"

event=${GITHUB_EVENT_NAME:-} ref=${GITHUB_REF:-}
[[ $event == pull_request_target ]] \
  && die "pull_request_target runs a pull request's code with the base branch's permissions: use pull_request"
canary=false
if [[ $COMMAND == apply ]]; then
  [[ -n ${APPLY_ROLE:-} ]] || die "apply needs apply-role"
  [[ $event != pull_request* ]] || die "a pull request never applies: merge it"
  [[ $ref == "$APPLY_REF" ]] || die "apply runs only on $APPLY_REF, this run is on ${ref:-?}"
  [[ ${PLAN_ID:-} == reviewed ]] || valid_plan_id "${PLAN_ID:-}" \
    || die "apply needs plan-id: the id of the reviewed plan, or 'reviewed' for the one in the merged pull request"
  role=$APPLY_ROLE
else
  role=$PLAN_ROLE
  [[ -n ${APPLY_ROLE:-} && ( $event == pull_request || $ref != "$APPLY_REF" ) ]] && canary=true
fi

session="ci-steps-$COMMAND-${GITHUB_RUN_ID:-0}-${GITHUB_RUN_ATTEMPT:-1}"
report=$(mktemp "${RUNNER_TEMP:?}/terraform-report.XXXXXX")
echo "$COMMAND $TARGET with $role"
{ echo "role=$role"; echo "session=${session:0:64}"; echo "report=$report"; echo "canary=$canary"; } >>"${GITHUB_OUTPUT:?}"
