#!/usr/bin/env bash
# Deploy an image, pinned by digest, to ECS, Cloud Run or Azure Container Apps, then wait until the new version runs.
#   ecs:            a new revision of the service's task definition with the image, update-service, then the deployment
#                   of that revision must be PRIMARY and COMPLETED; FAILED or a rollback (circuit breaker) fails.
#   cloud-run:      gcloud run services update --image (--async), then Ready with the new revision serving all traffic.
#   container-apps: az containerapp update --image, then the new revision Provisioned and running, with all traffic.
# Env: PLATFORM, IMAGE, SERVICE, CONTAINER, CLUSTER, REGION_INPUT, PROJECT, RESOURCE_GROUP, TIMEOUT.
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/common.sh"
set -euo pipefail
[[ ${IMAGE:-} =~ ^[a-z0-9][a-z0-9._/:-]*(:[A-Za-z0-9_][A-Za-z0-9_.-]{0,127})?@sha256:[0-9a-f]{64}$ ]] \
  || die "image must be pinned by digest (registry/repo@sha256:<64 hex>), not '${IMAGE:-}'"
[[ ${SERVICE:-} =~ ^[A-Za-z0-9][A-Za-z0-9_-]{0,254}$ ]] || die "service must be a service name, not '${SERVICE:-}'"
CONTAINER=${CONTAINER:-}
[[ $CONTAINER =~ ^[A-Za-z0-9_.-]*$ ]] || die "container '$CONTAINER' is not a container name"
TIMEOUT=${TIMEOUT:-600}
[[ $TIMEOUT =~ ^[0-9]+$ ]] || die "timeout must be a number of seconds, not '$TIMEOUT'"
tmp=$(mktemp -d "${RUNNER_TEMP:?}/deploy-container.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
deadline=$((SECONDS + TIMEOUT)) n=0 state='no answer yet' revision='' url=''

# pick_container NAMES (one per line): the container to update, by the input or as the only one.
pick_container() {
  local names=$1
  if [[ -n $CONTAINER ]]; then
    grep -qxF -- "$CONTAINER" <<<"$names" || die "no container '$CONTAINER' in $SERVICE (it has: $(tr '\n' ' ' <<<"$names"))"
    printf '%s' "$CONTAINER"
  elif [[ $(grep -c . <<<"$names") -gt 1 ]]; then
    die "$SERVICE has several containers ($(tr '\n' ' ' <<<"$names")): set container"
  else
    printf '%s' "$names"
  fi
}

# verdict V: ok[:x] ends the wait, failed:<why> fails it, wait:<state> polls again (until the deadline).
until_done() {
  local what=$1 v
  while :; do
    n=$((n + 1))
    v=$("$2") || v="wait:$v"
    case $v in
      ok*) return 0 ;;
      failed:*) "${3:-true}"; die "$what: ${v#failed:}" ;;
      wait:*) state=${v#wait:} ;;
    esac
    ((SECONDS < deadline)) || { "${3:-true}"; die "$what: not done after ${TIMEOUT}s; last: $state"; }
    echo "  $state"
    sleep 5
  done
}

# --- ECS
ecs_poll() {
  aws_ ecs describe-services --cluster "$CLUSTER" --services "$SERVICE" >"$tmp/svc.json" 2>"$tmp/err" \
    || { echo "describe-services: $(tail -1 "$tmp/err")"; return 1; }
  # update-service creates the deployment at once: from the second poll on, a missing one was rolled back and pruned.
  jq -r --arg td "$new" --argjson n "$n" '.services[0] as $s | ($s.deployments // []) as $d
    | ($d | map(select(.taskDefinition == $td)) | .[0]) as $mine | ($d | map(select(.status == "PRIMARY")) | .[0]) as $primary
    | def short: split("/") | last;
    if $mine == null then
      (if $n > 1 and $primary != null then "failed:rolled back: \($primary.taskDefinition | short) is the primary deployment again"
       else "wait:no deployment of \($td | short) yet" end)
    elif $mine.rolloutState == "FAILED" then "failed:the deployment failed: \($mine.rolloutStateReason // "no reason given")"
    elif $mine.status != "PRIMARY" then "failed:no longer the primary deployment: \($primary.taskDefinition // "?" | short) is"
    elif $mine.rolloutState == "COMPLETED" then "ok"
    elif $mine.rolloutState == null and $mine.runningCount == $mine.desiredCount and ($mine.pendingCount // 0) == 0 and ($d | length) == 1 then "ok"
    else "wait:\($mine.rolloutState // "IN_PROGRESS"), running \($mine.runningCount // 0)/\($mine.desiredCount // 0), pending \($mine.pendingCount // 0), failed tasks \($mine.failedTasks // 0)"
    end' "$tmp/svc.json"
}
ecs_events() {
  [[ -s $tmp/svc.json ]] || return 0
  echo "Latest service events:"
  jq -r '.services[0].events // [] | .[:6][] | "  \(.createdAt) \(.message)"' "$tmp/svc.json" 2>/dev/null || true
}
ecs() {
  [[ ${CLUSTER:-} =~ ^[A-Za-z0-9:/_.-]+$ ]] || die "cluster is required for ecs (a name or ARN)"
  region=${REGION_INPUT:-${AWS_REGION:-${AWS_DEFAULT_REGION:-}}}
  [[ $region =~ ^[a-z]{2}(-[a-z]+)+-[0-9]+$ ]] || die "region (or AWS_REGION from auth/aws) must be an AWS region, not '$region'"
  aws_() { aws --region "$region" --output json "$@"; }
  aws_ ecs describe-services --cluster "$CLUSTER" --services "$SERVICE" >"$tmp/svc.json" || die "can't describe $SERVICE in $CLUSTER ($region)"
  jq -e '.services[0].status == "ACTIVE"' "$tmp/svc.json" >/dev/null \
    || die "no ACTIVE service $SERVICE in $CLUSTER ($region): $(jq -c '[.failures[]? | .reason] + [.services[0].status // empty]' "$tmp/svc.json")"
  ctrl=$(jq -r '.services[0].deploymentController.type // "ECS"' "$tmp/svc.json")
  [[ $ctrl == ECS ]] || die "$SERVICE uses the $ctrl deployment controller: only ECS rolling updates are supported"
  old=$(jq -r '.services[0].taskDefinition' "$tmp/svc.json")
  aws_ ecs describe-task-definition --task-definition "$old" --include TAGS >"$tmp/td.json" || die "can't read $old"
  name=$(pick_container "$(jq -r '.taskDefinition.containerDefinitions[].name' "$tmp/td.json")")
  # The service's task definition with the new image; describe's read-only fields dropped, its tags kept.
  jq --arg c "$name" --arg i "$IMAGE" '(.tags // []) as $tags | .taskDefinition
    | .containerDefinitions |= map(if .name == $c then .image = $i else . end)
    | del(.taskDefinitionArn, .revision, .status, .requiresAttributes, .compatibilities, .registeredAt, .registeredBy, .deregisteredAt)
    | if ($tags | length) > 0 then .tags = $tags else . end' "$tmp/td.json" >"$tmp/new-td.json"
  new=$(aws_ ecs register-task-definition --cli-input-json "file://$tmp/new-td.json" | jq -r '.taskDefinition.taskDefinitionArn // empty') \
    || die "register-task-definition failed"
  [[ $new == arn:* ]] || die "register-task-definition returned no ARN"
  echo "Registered ${new##*/} (from ${old##*/}, container $name -> $IMAGE)"
  aws_ ecs update-service --cluster "$CLUSTER" --service "$SERVICE" --task-definition "$new" >/dev/null || die "update-service failed"
  echo "Waiting for $SERVICE to run ${new##*/}"
  until_done "$SERVICE in $CLUSTER" ecs_poll ecs_events
  revision=$new
}

# --- Cloud Run
run_poll() {
  gcloud run services describe "$SERVICE" "${g[@]}" --format json >"$tmp/svc.json" 2>"$tmp/err" \
    || { echo "describe: $(tail -1 "$tmp/err")"; return 1; }
  jq -r '(.status.conditions // [] | map(select(.type == "Ready")) | .[0]) as $r
    | if (.status.observedGeneration // 0) < (.metadata.generation // 0) then "wait:generation \(.metadata.generation) not observed yet"
      elif $r.status == "True" and .status.latestReadyRevisionName == .status.latestCreatedRevisionName then "ok"
      elif $r.status == "False" then "failed:revision \(.status.latestCreatedRevisionName // "?") is not ready: \($r.message // $r.reason // "no reason given")"
      else "wait:\(.status.latestCreatedRevisionName // "a new revision"): \($r.reason // "deploying") \($r.message // "")" end' "$tmp/svc.json"
}
cloud_run() {
  [[ ${REGION_INPUT:-} =~ ^[a-z]+-[a-z]+[0-9]+$ ]] || die "region is required for cloud-run (europe-west1), not '${REGION_INPUT:-}'"
  [[ -z ${PROJECT:-} || $PROJECT =~ ^[a-z][a-z0-9-]{4,28}[a-z0-9]$ ]] || die "project '$PROJECT' is not a project id"
  g=(--region "$REGION_INPUT" --quiet)
  [[ -z ${PROJECT:-} ]] || g+=(--project "$PROJECT")
  gcloud run services describe "$SERVICE" "${g[@]}" --format json >"$tmp/svc.json" || die "can't read the Cloud Run service $SERVICE ($REGION_INPUT)"
  name=$(pick_container "$(jq -r '.spec.template.spec.containers[] | .name // ""' "$tmp/svc.json")")
  args=(run services update "$SERVICE" "${g[@]}")
  # --container comes first: the flags after it are that container's.
  [[ -z $name ]] || args+=(--container "$name")
  args+=(--image "$IMAGE" --async)
  gcloud "${args[@]}" || die "gcloud run services update failed"
  echo "Waiting for $SERVICE to serve $IMAGE"
  until_done "$SERVICE ($REGION_INPUT)" run_poll
  revision=$(jq -r '.status.latestReadyRevisionName' "$tmp/svc.json") url=$(jq -r '.status.url // ""' "$tmp/svc.json")
  got=$(jq -r --arg c "$name" '.spec.template.spec.containers[] | select((.name // "") == $c) | .image' "$tmp/svc.json")
  [[ $got == "$IMAGE" ]] || die "$SERVICE runs $got now, not $IMAGE: another deploy came in"
  share=$(jq -r --arg r "$revision" '[.status.traffic[]? | select(.revisionName == $r or .latestRevision == true) | .percent // 0] | add // 0' "$tmp/svc.json")
  [[ $share == 100 ]] || die "$revision is ready but serves ${share}% of the traffic: the service pins its traffic (gcloud run services update-traffic $SERVICE --to-latest)"
}

# --- Azure Container Apps
aca_poll() {
  az containerapp revision show --name "$SERVICE" --resource-group "$RESOURCE_GROUP" --revision "$rev" --output json >"$tmp/rev.json" 2>"$tmp/err" \
    || { echo "revision show: $(tail -1 "$tmp/err")"; return 1; }
  jq -r '.properties as $p | ($p.runningState // "") as $run
    | if $p.provisioningState == "Failed" then "failed:provisioning failed: \($p.provisioningError // "no reason given")"
      elif ($run | test("Failed$")) or $run == "Degraded" or $run == "Stopped" then "failed:\($run): \($p.runningStateDetails // "no details")"
      elif $p.provisioningState == "Provisioned" and ($run | startswith("Running")) and $p.healthState != "Unhealthy" then "ok"
      else "wait:\($p.provisioningState // "?"), \(if $run == "" then "not running yet" else $run end), health \($p.healthState // "?") \($p.runningStateDetails // "")" end' "$tmp/rev.json"
}
container_apps() {
  [[ ${RESOURCE_GROUP:-} =~ ^[A-Za-z0-9._()-]+$ ]] || die "resource-group is required for container-apps"
  az containerapp show --name "$SERVICE" --resource-group "$RESOURCE_GROUP" --output json >"$tmp/app.json" \
    || die "can't read the Container App $SERVICE in $RESOURCE_GROUP"
  name=$(pick_container "$(jq -r '.properties.template.containers[].name' "$tmp/app.json")")
  az containerapp update --name "$SERVICE" --resource-group "$RESOURCE_GROUP" --container-name "$name" --image "$IMAGE" \
    --output json >"$tmp/app.json" || die "az containerapp update failed"
  rev=$(jq -r '.properties.latestRevisionName // empty' "$tmp/app.json")
  [[ -n $rev ]] || die "az containerapp update returned no revision"
  echo "Waiting for revision $rev of $SERVICE"
  until_done "revision $rev of $SERVICE" aca_poll
  got=$(jq -r --arg c "$name" '.properties.template.containers[] | select(.name == $c) | .image' "$tmp/rev.json")
  [[ $got == "$IMAGE" ]] || die "revision $rev runs $got, not $IMAGE: another deploy came in"
  if jq -e '.properties.configuration.ingress.traffic // [] | length > 0' "$tmp/app.json" >/dev/null; then
    share=$(jq -r --arg r "$rev" '[.properties.configuration.ingress.traffic[] | select(.revisionName == $r or .latestRevision == true) | .weight // 0] | add // 0' "$tmp/app.json")
    [[ $share == 100 ]] || die "$rev runs but gets ${share}% of the traffic (revision mode $(jq -r '.properties.configuration.activeRevisionsMode // "?"' "$tmp/app.json")): az containerapp ingress traffic set"
  fi
  revision=$rev
  fqdn=$(jq -r '.properties.configuration.ingress.fqdn // empty' "$tmp/app.json")
  [[ -z $fqdn ]] || url=https://$fqdn
}

case ${PLATFORM:-} in
  ecs) command -v aws >/dev/null || die "the aws CLI is not installed"; ecs ;;
  cloud-run) command -v gcloud >/dev/null || die "the gcloud CLI is not installed"; cloud_run ;;
  container-apps) command -v az >/dev/null || die "the az CLI is not installed"; container_apps ;;
  *) die "unsupported platform '${PLATFORM:-}' (ecs|cloud-run|container-apps)" ;;
esac
echo "$SERVICE runs $IMAGE ($revision)${url:+ at $url}"
{ echo "revision=$revision"; echo "url=$url"; } >>"$GITHUB_OUTPUT"
[[ -z ${GITHUB_STEP_SUMMARY:-} ]] || echo "**$PLATFORM** $SERVICE runs \`$IMAGE\` ($revision)${url:+, $url}" >>"$GITHUB_STEP_SUMMARY"
