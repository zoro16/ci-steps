#!/usr/bin/env bash
# deploy.yml: its check step (taken from the workflow and run as GitHub runs it) refuses inputs that can't work
# together, and passes the ones that can; the Argo CD and Flux waits are wired to the inputs, in deploy.yml and in the
# cd.yml and release.yml jobs that call it.
# Env: YQ_BIN (a local mikefarah yq v4; default: the pinned container image).
# shellcheck disable=SC2016  # the workflows' ${{ }} expressions are compared as written
set -euo pipefail
cd "$(dirname "$0")/.."
YQ=mikefarah/yq:4.55.1@sha256:fa87b3ad7c976c0bed64906caf15d7038da29b47d70259a613aa7694de6dc71b
yq() { if [[ -n ${YQ_BIN:-} ]]; then command "$YQ_BIN" "$@"; else docker run --rm -i -v "$PWD:/w:ro" -w /w "$YQ" "$@"; fi; }
d=$(mktemp -d) && trap 'rm -rf "$d"' EXIT
n=0 checks=0
ok() { checks=$((checks + 1)); echo "✓ $1"; }
bad() { checks=$((checks + 1)); n=$((n + 1)); echo "✗ $1"; }

wf=.github/workflows/deploy.yml
yq -r '.jobs.deploy.steps[] | select(.id == "check") | .run' "$wf" >"$d/check.sh"
[[ -s $d/check.sh ]] || { echo "✗ no step with id check in $wf"; exit 1; }

# The step's env names the inputs it checks.
got=$(yq -o=json -I=0 '.jobs.deploy.steps[] | select(.id == "check") | .env | with_entries(select(.key | test("^(MODE|APPLY|ROLE|REGION|CLUSTER|OVERLAY|ARGOCD_APP|ARGOCD_SERVER|FLUX_KS)$")))' "$wf")
want='{"MODE":"${{ inputs.mode }}","APPLY":"${{ inputs.apply }}","ROLE":"${{ inputs.aws-role }}","REGION":"${{ inputs.aws-region }}","CLUSTER":"${{ inputs.cluster }}","OVERLAY":"${{ inputs.overlay }}","ARGOCD_APP":"${{ inputs.argocd-application }}","ARGOCD_SERVER":"${{ inputs.argocd-server }}","FLUX_KS":"${{ inputs.flux-kustomization }}"}'
if [[ $(jq -S . <<<"$got") == $(jq -S . <<<"$want") ]]; then ok "check step: env from the inputs it checks"
else bad "check step env: got $got"; fi

# The App token is for the manifests repository's owner, and asks for pull requests only in mode pr.
got=$(yq -r '.jobs.deploy.steps[] | select(.id == "app") | .with | .owner + "|" + ."permission-pull-requests"' "$wf")
if [[ $got == '${{ steps.check.outputs.owner }}|${{ inputs.mode == '"'pr' && 'write' || ''"' }}' ]]; then ok "App token: the manifests owner, pull requests only in mode pr"; else bad "App token: $got"; fi

# check WANT [ERROR] -- VAR=VALUE...: runs the step's script (bash -e, as GitHub does) with the defaults plus VARs.
check() {
  local want=$1 msg=$2; shift 3
  : >"$d/out"
  if env -i PATH="$PATH" GITHUB_OUTPUT="$d/out" MODE=push APPLY=false ROLE='' REGION='' CLUSTER='' VERSION=1.3.0+build.5 \
    REPOSITORY=o/manifests OVERLAY=apps/api/overlays/dev ARGOCD_APP='' ARGOCD_SERVER='' FLUX_KS='' "$@" \
    bash --noprofile --norc -eo pipefail "$d/check.sh" >"$d/log" 2>&1; then got=pass; else got=fail; fi
  if [[ $got != "$want" ]]; then bad "$*: $got, expected $want: $(tr '\n' ' ' <"$d/log")"
  elif [[ $want == fail ]] && ! grep -qF -- "$msg" "$d/log"; then bad "$*: failed without '$msg': $(tr '\n' ' ' <"$d/log")"
  elif [[ $want == fail ]]; then ok "$*: refused ($(sed -n 's/^::error:://p' "$d/log"))"
  else ok "${*:-defaults}: accepted"; fi
}
eks=(ROLE=arn:aws:iam::123456789012:role/deploy REGION=eu-west-1 CLUSTER=dev)
check pass '' --
if [[ $(sort "$d/out" | tr '\n' ' ') == 'owner=o repo=manifests tag=1.3.0_build.5 ' ]]; then ok "outputs: the image tag ('+' as '_') and the repository name"
else bad "outputs: $(tr '\n' ' ' <"$d/out")"; fi
check fail 'argocd-application needs mode push' -- ARGOCD_APP=api-dev ARGOCD_SERVER=https://argocd.example MODE=pr
check fail 'argocd-application needs argocd-server' -- ARGOCD_APP=api-dev
check pass '' -- ARGOCD_APP=api-dev ARGOCD_SERVER=https://argocd.example
check fail 'apply needs a kustomize overlay' -- APPLY=true OVERLAY=apps/api/values-dev.yaml "${eks[@]}"
check fail 'apply needs mode push' -- APPLY=true MODE=pr "${eks[@]}"
check fail 'apply needs aws-role, aws-region and cluster' -- APPLY=true ROLE=arn:aws:iam::123456789012:role/deploy
check pass '' -- APPLY=true "${eks[@]}"
check fail 'flux-kustomization needs mode push' -- FLUX_KS=apps MODE=pr "${eks[@]}"
check fail 'flux-kustomization with apply' -- FLUX_KS=apps APPLY=true "${eks[@]}"
check fail 'flux-kustomization with argocd-application' -- FLUX_KS=apps ARGOCD_APP=api-dev ARGOCD_SERVER=https://argocd.example "${eks[@]}"
check fail 'flux-kustomization needs aws-role, aws-region and cluster' -- FLUX_KS=apps REGION=eu-west-1 CLUSTER=dev
check fail 'flux-helm-release needs flux-kustomization' -- FLUX_HR=api "${eks[@]}"
check pass '' -- FLUX_KS=apps FLUX_HR=api "${eks[@]}"
check pass '' -- FLUX_KS=flux-system/apps "${eks[@]}"
check pass '' -- FLUX_KS=apps OVERLAY=apps/api/values-dev.yaml "${eks[@]}"

# The steps after it: the EKS login runs for apply and for the Flux wait, each wait gets the commit and the digest.
got=$(yq -o=json -I=0 '[.jobs.deploy.steps[] | select(.uses // "" | test("/(auth/aws|auth/kubernetes|auth/cleanup|deploy/kubernetes|deploy/argocd-wait|deploy/flux-wait)$"))
  | {"key": (.uses | sub("^\$/"; "")), "value": .if}] | from_entries' "$wf")
want='{"auth/aws":"inputs.apply || inputs.flux-kustomization != '"''"'","auth/kubernetes":"inputs.apply || inputs.flux-kustomization != '"''"'","deploy/kubernetes":"inputs.apply","deploy/argocd-wait":"inputs.argocd-application != '"''"'","deploy/flux-wait":"inputs.flux-kustomization != '"''"'","auth/cleanup":"always() \u0026\u0026 (inputs.apply || inputs.flux-kustomization != '"''"')"}'
if [[ $(jq -S . <<<"$got") == $(jq -S . <<<"$want") ]]; then ok "steps: the EKS login for apply and the Flux wait, cleanup always after either"
else bad "step conditions: got $got"; fi
got=$(yq -o=json -I=0 '.jobs.deploy.steps[] | select(.uses // "" | test("/deploy/flux-wait$")) | .with' "$wf")
want='{"kustomization":"${{ inputs.flux-kustomization }}","helm-release":"${{ inputs.flux-helm-release }}","digest":"${{ inputs.digest }}","revision":"${{ steps.manifests.outputs.commit }}","reconcile":"${{ inputs.flux-reconcile }}","timeout":"${{ inputs.flux-timeout }}"}'
if [[ $(jq -S . <<<"$got") == $(jq -S . <<<"$want") ]]; then ok "deploy/flux-wait: the inputs, this commit and the digest"; else bad "deploy/flux-wait with: $got"; fi
got=$(yq -o=json -I=0 '.jobs.deploy.steps[] | select(.uses // "" | test("/deploy/argocd-wait$")) | .with | {"digest": .digest, "revision": .revision}' "$wf")
if [[ $got == '{"digest":"${{ inputs.digest }}","revision":"${{ steps.manifests.outputs.commit }}"}' ]]; then ok "deploy/argocd-wait: this commit and the digest"; else bad "deploy/argocd-wait with: $got"; fi

# The callers pass each environment's own waits through.
for c in cd:dev cd:staging release:production; do
  f=.github/workflows/${c%%:*}.yml e=${c#*:}
  got=$(yq -o=json -I=0 ".jobs.$e.with | {\"argocd-application\": .\"argocd-application\", \"flux-kustomization\": .\"flux-kustomization\", \"flux-helm-release\": .\"flux-helm-release\", \"flux-reconcile\": .\"flux-reconcile\", \"flux-timeout\": .\"flux-timeout\"}" "$f")
  want="{\"argocd-application\":\"\${{ inputs.$e-argocd-application }}\",\"flux-kustomization\":\"\${{ inputs.$e-flux-kustomization }}\",\"flux-helm-release\":\"\${{ inputs.$e-flux-helm-release }}\",\"flux-reconcile\":\"\${{ inputs.flux-reconcile }}\",\"flux-timeout\":\"\${{ inputs.flux-timeout }}\"}"
  if [[ $got == "$want" ]]; then ok "$f job $e: its own Argo CD and Flux waits"; else bad "$f job $e: got $got"; fi
done

# An older run can't undo a newer deploy: cd.yml asks for it, deploy.yml passes it on, and before it applies the overlay
# it checks again, with the same image, that nothing newer landed.
got=$(yq -o=json -I=0 '[.jobs.dev.with."refuse-older", .jobs.staging.with."refuse-older"]' .github/workflows/cd.yml)
if [[ $got == '[true,true]' ]]; then ok "cd.yml: dev and staging refuse an older version"; else bad "cd.yml refuse-older: $got"; fi
got=$(yq -o=json -I=0 '[.jobs.deploy.steps[] | select(.uses // "" | test("/deploy/(manifests|kubernetes)$")) | {"uses": .uses, "if": .if, "with": .with}]' "$wf")
if jq -e 'length == 3 and (.[0].uses | endswith("/manifests")) and .[0].if == null and .[0].with."refuse-older" == "${{ inputs.refuse-older }}"
  and (.[1].uses | endswith("/manifests")) and .[1].if == "inputs.apply && inputs.refuse-older" and .[1].with."refuse-older" == "true"
  and ((.[0].with | del(.mode, .message, ."refuse-older")) == (.[1].with | del(."refuse-older"))) and (.[2].uses | endswith("/kubernetes"))' <<<"$got" >/dev/null; then
  ok "deploy.yml: checks for a newer version again right before it applies"
else bad "deploy.yml refuse-older steps: $got"; fi

echo "$checks checks, $n failed"
[[ $n == 0 ]] && echo "all deploy.yml checks passed"
[[ $n == 0 ]]
