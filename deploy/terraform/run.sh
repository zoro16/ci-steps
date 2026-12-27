#!/usr/bin/env bash
# Run the driver for one target. plan and drift: `DRIVER plan TARGET --report FILE -- -lock=false ARGS` (no state
# lock, so the plan role needs only read access to the state); drift fails when the plan isn't empty. apply:
# `DRIVER apply TARGET --plan-id ID --report FILE -- -lock-timeout=10m ARGS`, which plans again under the lock and
# applies only if the plan id is still ID. The driver writes changed, summary and plan_id (one line each) to
# GITHUB_OUTPUT; they become this step's changed, summary and plan-id.
# Env: TARGET, COMMAND, PLAN_ID, REPORT, DRIVER, DRIVER_FROM_PR, TERRAFORM_ARGS, TF_VARS (TF_VAR_<name>=<value> lines).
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
GITHUB_OUTPUT=$out "$DRIVER_PATH" "${args[@]}"
rc=$?
set -e
value() { sed -n "s/^$1=//p" "$out" | tail -1; }
changed=$(value changed) summary=$(value summary) id=$(value plan_id)
rm -f "$out"
valid_plan_id "$id" || id=
[[ $changed == true || $changed == false ]] || changed=
{ echo "changed=$changed"; echo "plan-id=$id"; } >>"${GITHUB_OUTPUT:?}"
d="ci_steps_$(head -c 16 /dev/urandom | od -An -tx1 | tr -d ' \n')"
printf 'summary<<%s\n%s\n%s\n' "$d" "$summary" "$d" >>"$GITHUB_OUTPUT"

(( rc == 0 )) || die "$DRIVER $COMMAND $TARGET failed (exit $rc)"
[[ -n $changed ]] || die "$DRIVER wrote no changed=true|false to GITHUB_OUTPUT"
if [[ $COMMAND == drift && $changed == true ]]; then die "$TARGET differs from the code: $summary"; fi
echo "$TARGET: ${summary:-no changes}${id:+ (plan $id)}"
