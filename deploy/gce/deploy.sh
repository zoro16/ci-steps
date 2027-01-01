#!/usr/bin/env bash
# Ask the ci-steps agent on each VM to run an image, through instance metadata, and wait for its guest-attribute report.
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/common.sh"
set -euo pipefail
: "${PROJECT:?}" "${ZONE:?}" "${INSTANCES:?}" "${SERVICE:?}" "${IMAGE:?}" "${TIMEOUT:?}"

[[ $SERVICE =~ ^[a-z0-9][a-z0-9_-]*$ ]] || die "service must be a docker compose service name, not '$SERVICE'"
[[ $IMAGE =~ ^[a-z0-9.-]+(:[0-9]+)?/[a-z0-9._/-]+(:[A-Za-z0-9._-]+)?@sha256:[0-9a-f]{64}$ ]] \
  || die "image must be pinned by digest (registry/name@sha256:...), not '$IMAGE'"
[[ $TIMEOUT =~ ^[0-9]+$ ]] || die "timeout must be seconds, not '$TIMEOUT'"
read -ra vms <<<"${INSTANCES//$'\n'/ }"
(( ${#vms[@]} )) || die "no instances"

if [[ ${METHOD:-agent} == iap-ssh ]]; then
  [[ $COMPOSE_DIR =~ ^/[A-Za-z0-9._/-]+$ ]] || die "compose-dir must be an absolute path, not '$COMPOSE_DIR'"
  agent=$(dirname "${BASH_SOURCE[0]}")/agent/ci-steps-agent
  # The VM gets the agent script on stdin; sudo, because docker needs root (OS Login admin).
  remote=$(printf '%q ' sudo env "COMPOSE_DIR=$COMPOSE_DIR" "SERVICES=$SERVICE" "ALLOWED_IMAGES=${IMAGE%/*}/" \
    "HEALTH_TIMEOUT=$TIMEOUT" bash -s -- run "$SERVICE" "$IMAGE")
  failed=0
  for vm in "${vms[@]}"; do
    if out=$(ssh -o BatchMode=yes "$vm" "$remote" <"$agent" 2>"$RUNNER_TEMP/ssh-$vm.err"); then
      echo "$vm: $SERVICE is running $IMAGE"
    else
      echo "::error::$vm: ${out:-ssh failed: $(tail -1 "$RUNNER_TEMP/ssh-$vm.err")}"; failed=1
    fi
  done
  (( failed == 0 )) || die "deploy failed on at least one VM"
  echo "### Deployed \`$IMAGE\` as \`$SERVICE\` to ${vms[*]} (IAP SSH)" >>"$GITHUB_STEP_SUMMARY"
  exit 0
fi
[[ ${METHOD:-agent} == agent ]] || die "method must be agent or iap-ssh, not '$METHOD'"

# Unique per image reference (registry, path and digest), so an earlier report never counts for a different image;
# the same image again is a no-op.
ref=$(printf '%s' "$IMAGE" | if command -v sha256sum >/dev/null; then sha256sum; else shasum -a 256; fi)  # older macOS: shasum
id="${GITHUB_RUN_ID:-local}-${GITHUB_RUN_ATTEMPT:-1}-$SERVICE-${ref:0:12}"
echo "deploy-id=$id" >>"$GITHUB_OUTPUT"
value=$(mktemp)
jq -nc --arg id "$id" --arg service "$SERVICE" --arg image "$IMAGE" '{id: $id, service: $service, image: $image}' >"$value"

for vm in "${vms[@]}"; do
  gcloud compute instances add-metadata "$vm" --project "$PROJECT" --zone "$ZONE" \
    --metadata-from-file "ci-steps-deploy-$SERVICE=$value" >/dev/null || die "$vm: could not set metadata (gcloud's message is above; needs compute.instances.setMetadata on the VM, and iam.serviceAccounts.actAs on the service account it runs as)"
  echo "$vm: asked to run $IMAGE as $SERVICE ($id)"
done

# The agent writes guest attribute ci-steps/<service> = "<deploy-id> running|ok|failed: <reason>".
deadline=$((SECONDS + TIMEOUT)) pending=("${vms[@]}") failed=0 err=$(mktemp) said=''
while (( ${#pending[@]} )); do
  left=()
  for vm in "${pending[@]}"; do
    report=$(gcloud compute instances get-guest-attributes "$vm" --project "$PROJECT" --zone "$ZONE" \
      --query-path "ci-steps/$SERVICE" --format json 2>"$err" | jq -r '.[0].value // ""' || true)
    # No report yet is an error too. This one doesn't go away:
    if grep -q "Required '[^']*getGuestAttributes' permission" "$err"; then
      die "$vm: asked to run the image, but its report can't be read: needs compute.instances.getGuestAttributes ($(tr '\n' ' ' <"$err"))"
    fi
    [[ ! -s $err ]] || said="; gcloud's last answer: $(tr '\n' ' ' <"$err")"
    case $report in
      "$id ok") echo "$vm: $SERVICE is running $IMAGE" ;;
      "$id failed"*) echo "::error::$vm: ${report#"$id "}"; failed=1 ;;
      *) left+=("$vm") ;;
    esac
  done
  pending=(${left[@]+"${left[@]}"})
  (( ${#pending[@]} )) || break
  if (( SECONDS >= deadline )); then
    die "no report after ${TIMEOUT}s from: ${pending[*]} (is the ci-steps agent running there, with guest attributes enabled?$said)"
  fi
  sleep 5
done
(( failed == 0 )) || die "deploy failed on at least one VM"
echo "### Deployed \`$IMAGE\` as \`$SERVICE\` to ${vms[*]}" >>"$GITHUB_STEP_SUMMARY"
