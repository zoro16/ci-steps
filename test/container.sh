#!/usr/bin/env bash
# deploy/container against fake aws, gcloud and az CLIs (test/fixtures/container) that replay each platform's JSON as a
# rollout goes on, one scenario at a time (SCENARIO): a good rollout, a failure, a rollback, pinned traffic, another
# deploy racing in, a timeout, and the refusals. The fakes log their arguments, so the calls themselves are checked too.
# shellcheck disable=SC2015 # "check && ok || bad": ok and bad always succeed, so only one of them runs
set -euo pipefail
cd "$(dirname "$0")/.."
root=$PWD
t=$(mktemp -d)
trap 'rm -rf "$t"' EXIT
n=0 checks=0
ok() { checks=$((checks + 1)); echo "✓ $1"; }
bad() { checks=$((checks + 1)); n=$((n + 1)); echo "✗ $1"; }

D1=sha256:1111111111111111111111111111111111111111111111111111111111111111
D2=sha256:2222222222222222222222222222222222222222222222222222222222222222
IMG=123456789012.dkr.ecr.eu-central-1.amazonaws.com/shop/web@$D2

# deploy SCENARIO VAR=VALUE...: run the action's script in a fresh job.
deploy() {
  local s=$1; shift
  rm -rf "$t/fake" "$t/job" && mkdir -p "$t/fake" "$t/job" && : >"$t/job/out" && : >"$t/fake/calls"
  env -i PATH="$root/test/fixtures/container:$PATH" RUNNER_TEMP="$t/job" GITHUB_OUTPUT="$t/job/out" GITHUB_STEP_SUMMARY="$t/job/summary" FAKE="$t/fake" \
    FAKE_LIB="$root/test/fixtures/container/fake-lib.sh" SCENARIO="$s" IMG_OLD="${IMG%"$D2"}$D1" IMG_NEW="$IMG" IMAGE="$IMG" TIMEOUT=300 "$@" \
    "$BASH" "$root/deploy/container/deploy.sh" >"$t/job/log" 2>&1
}
said() { grep -qF -- "$1" "$t/job/log"; }
out() { sed -n "s/^$1=//p" "$t/job/out"; }
expect_fail() { # NAME WANT SCENARIO VAR=VALUE...
  local name=$1 want=$2; shift 2
  if deploy "$@"; then bad "$name: passed"
  elif said "$want"; then ok "$name: fails ($(sed -n 's/^::error:://p' "$t/job/log" | head -1 | cut -c1-120))"
  else bad "$name: failed without '$want': $(tail -3 "$t/job/log")"; fi
}

# --- ECS
ECS=(PLATFORM=ecs SERVICE=web CLUSTER=shop AWS_REGION=eu-central-1)
if deploy ok "${ECS[@]}"; then ok "ecs: deployed"; else bad "ecs: $(cat "$t/job/log")"; fi
r=$t/fake/registered.json
[[ $(jq -r '.containerDefinitions[] | select(.name == "web") | .image' "$r") == "$IMG" ]] && ok "ecs: the new revision has the image" || bad "ecs image: $(jq -c . "$r")"
[[ $(jq -c '[has("taskDefinitionArn", "revision", "status", "requiresAttributes", "compatibilities", "registeredAt", "registeredBy")] | any' "$r") == false ]] \
  && ok "ecs: describe's read-only fields dropped" || bad "ecs: read-only fields left: $(jq -c 'keys' "$r")"
[[ $(jq -c '{family, cpu, memory, tags}' "$r") == '{"family":"web","cpu":"256","memory":"512","tags":[{"key":"team","value":"shop"}]}' ]] \
  && ok "ecs: the rest kept, tags too" || bad "ecs: $(jq -c . "$r")"
[[ $(out revision) == arn:aws:ecs:eu-central-1:123456789012:task-definition/web:8 && -z $(out url) ]] && ok "ecs: output revision is the new task definition" || bad "ecs output: $(cat "$t/job/out")"
grep -q 'update-service --cluster shop --service web --task-definition arn:aws:ecs:eu-central-1:123456789012:task-definition/web:8' "$t/fake/calls" \
  && ok "ecs: update-service to the new revision" || bad "ecs calls: $(cat "$t/fake/calls")"
grep -qF "$IMG" "$t/job/summary" && ok "ecs: step summary" || bad "ecs summary"
if deploy ok "${ECS[@]}" SIDECAR=1 CONTAINER=web; then
  [[ $(jq -r '[.containerDefinitions[] | "\(.name)=\(.image | split("@")[0] | split(":")[0])"] | join(" ")' "$r") == 'web=123456789012.dkr.ecr.eu-central-1.amazonaws.com/shop/web log-router=public.ecr.aws/aws-observability/aws-for-fluent-bit' ]] \
    && [[ $(jq -r '.containerDefinitions[] | select(.name == "log-router") | .image' "$r") == public.ecr.aws/aws-observability/aws-for-fluent-bit:3 ]] \
    && ok "ecs: with a sidecar, only the named container changes" || bad "ecs sidecar: $(jq -c .containerDefinitions "$r")"
else bad "ecs sidecar: $(cat "$t/job/log")"; fi
deploy lagging "${ECS[@]}" && ok "ecs: a deployment not listed at the first poll is waited for" || bad "ecs lagging: $(tail -2 "$t/job/log")"
deploy norollout "${ECS[@]}" && ok "ecs: no rolloutState: done when the primary runs all tasks alone" || bad "ecs norollout: $(tail -2 "$t/job/log")"
deploy ok "${ECS[@]}" AWS_REGION= REGION_INPUT=eu-central-1 && ok "ecs: region input" || bad "ecs region input: $(tail -2 "$t/job/log")"
expect_fail "ecs failed deployment" 'circuit breaker: tasks failed to start' failed "${ECS[@]}"
said '(service web) has started 1 tasks' && ok "ecs: the service events are shown on failure" || bad "ecs: no events"
expect_fail "ecs rolled back and pruned" 'rolled back: web:7 is the primary deployment again' pruned "${ECS[@]}"
expect_fail "ecs superseded" 'no longer the primary deployment: web:9 is' superseded "${ECS[@]}"
expect_fail "ecs timeout" 'not done after 0s; last: IN_PROGRESS, running 1/2' slow "${ECS[@]}" TIMEOUT=0
expect_fail "ecs blue/green" 'CODE_DEPLOY deployment controller' ok "${ECS[@]}" CTRL=CODE_DEPLOY
expect_fail "ecs missing service" 'no ACTIVE service web in shop (eu-central-1): ["MISSING"]' missing "${ECS[@]}"
expect_fail "ecs several containers" 'several containers (web log-router ): set container' ok "${ECS[@]}" SIDECAR=1
expect_fail "ecs unknown container" "no container 'api' in web" ok "${ECS[@]}" CONTAINER=api
expect_fail "ecs no cluster" 'cluster is required for ecs' ok "${ECS[@]}" CLUSTER=
expect_fail "ecs no region" 'must be an AWS region' ok "${ECS[@]}" AWS_REGION=
grep -qE 'register-task-definition|update-service' "$t/fake/calls" && bad "ecs: refused, but registered or updated" || ok "ecs: a refusal changes nothing"

# --- Cloud Run
RUN=(PLATFORM=cloud-run SERVICE=web REGION_INPUT=europe-west1 PROJECT=shop-prod-123)
if deploy ok "${RUN[@]}"; then ok "cloud-run: deployed"; else bad "cloud-run: $(cat "$t/job/log")"; fi
[[ $(out revision) == web-00004-xyz && $(out url) == https://web-abc-ew.a.run.app ]] && ok "cloud-run: outputs revision and url" || bad "cloud-run output: $(cat "$t/job/out")"
grep -qx "run services update web --region europe-west1 --quiet --project shop-prod-123 --image $IMG --async" "$t/fake/calls" \
  && ok "cloud-run: gcloud run services update --image --async, in the project" || bad "cloud-run calls: $(cat "$t/fake/calls")"
said 'generation 4 not observed yet' && said 'web-00004-xyz: deploying' && ok "cloud-run: waits for the generation, then the revision" || bad "cloud-run log: $(cat "$t/job/log")"
if deploy ok "${RUN[@]}" SIDECAR=1 CONTAINER=web; then
  grep -q -- "--quiet --project shop-prod-123 --container web --image $IMG --async" "$t/fake/calls" && ok "cloud-run: --container before --image" || bad "cloud-run sidecar: $(cat "$t/fake/calls")"
else bad "cloud-run sidecar: $(tail -3 "$t/job/log")"; fi
deploy lagready "${RUN[@]}" && [[ $(out revision) == web-00004-xyz ]] && ok "cloud-run: Ready on the old revision is not done" || bad "cloud-run lagready: $(out revision) $(tail -2 "$t/job/log")"
expect_fail "cloud-run revision not ready" 'failed to start and listen on the port' failed "${RUN[@]}"
expect_fail "cloud-run pinned traffic" 'serves 0% of the traffic: the service pins its traffic' pinned "${RUN[@]}"
expect_fail "cloud-run another deploy" 'another deploy came in' raced "${RUN[@]}"
expect_fail "cloud-run timeout" 'not done after 0s' slow "${RUN[@]}" TIMEOUT=0
expect_fail "cloud-run several containers" 'several containers' ok "${RUN[@]}" SIDECAR=1
expect_fail "cloud-run no region" 'region is required for cloud-run' ok "${RUN[@]}" REGION_INPUT=
expect_fail "cloud-run bad project" "project 'Shop' is not a project id" ok "${RUN[@]}" PROJECT=Shop

# --- Container Apps
ACA=(PLATFORM=container-apps SERVICE=web RESOURCE_GROUP=rg-shop)
if deploy ok "${ACA[@]}"; then ok "container-apps: deployed"; else bad "container-apps: $(cat "$t/job/log")"; fi
[[ $(out revision) == web--v2 && $(out url) == https://web.happy-sky.westeurope.azurecontainerapps.io ]] && ok "container-apps: outputs revision and url" || bad "aca output: $(cat "$t/job/out")"
grep -q "containerapp update --name web --resource-group rg-shop --container-name web --image $IMG" "$t/fake/calls" \
  && ok "container-apps: az containerapp update --image, the container named" || bad "aca calls: $(cat "$t/fake/calls")"
deploy ok "${ACA[@]}" SIDECAR=1 CONTAINER=web && ok "container-apps: a sidecar, with container" || bad "aca sidecar: $(tail -2 "$t/job/log")"
expect_fail "container-apps activation failed" 'ActivationFailed: Volume mount failure: secret not found' activation "${ACA[@]}"
expect_fail "container-apps degraded" 'Degraded: 1/2 replicas ready' degraded "${ACA[@]}"
expect_fail "container-apps provisioning failed" 'provisioning failed: ImagePullBackOff' provfail "${ACA[@]}"
expect_fail "container-apps unhealthy until the timeout" 'last: Provisioned, Running, health Unhealthy startup probe failing' slow "${ACA[@]}" TIMEOUT=0
expect_fail "container-apps no traffic for it" 'gets 0% of the traffic (revision mode Multiple)' pinned "${ACA[@]}" MODE=Multiple
expect_fail "container-apps another deploy" 'another deploy came in' raced "${ACA[@]}"
expect_fail "container-apps several containers" 'several containers' ok "${ACA[@]}" SIDECAR=1
expect_fail "container-apps no resource group" 'resource-group is required' ok "${ACA[@]}" RESOURCE_GROUP=

# --- the image and the platform
expect_fail "a tag without a digest" 'image must be pinned by digest' ok "${ECS[@]}" IMAGE=shop/web:1.2.3
expect_fail "a digest that is not one" 'image must be pinned by digest' ok "${ECS[@]}" IMAGE=shop/web@sha256:abc
deploy ok "${ECS[@]}" IMAGE="registry.example.com:5000/shop/web:1.2.3@$D2" && grep -q 'web:1.2.3@sha256:2222' "$t/fake/registered.json" \
  && ok "a registry port and a tag before the digest" || bad "port+tag: $(tail -2 "$t/job/log")"
expect_fail "unknown platform" "unsupported platform 'lambda'" ok PLATFORM=lambda SERVICE=web
expect_fail "bad service name" 'service must be a service name' ok "${ECS[@]}" 'SERVICE=web;rm'
expect_fail "bad timeout" 'timeout must be a number' ok "${ECS[@]}" TIMEOUT=10m

echo "$checks checks, $n failed"
[[ $n == 0 ]] && echo "all deploy/container checks passed"
[[ $n == 0 ]]
