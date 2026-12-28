#!/usr/bin/env bash
# Poll a Flux Kustomization (and a HelmRelease it applies) until this deploy is applied and its workloads have rolled
# out on the digest, or it fails. Reads Flux's objects with kubectl (the job's kubeconfig): get on them, and on the
# workloads in their inventory, is enough; RECONCILE=true also annotates them, which needs patch.
# Env: KUSTOMIZATION, HELM_RELEASE ([namespace/]name, default namespace flux-system), DIGEST, REVISION, RECONCILE,
# TIMEOUT.
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/common.sh"
set -euo pipefail
: "${KUSTOMIZATION:?}"
DIGEST=${DIGEST:-} REVISION=${REVISION:-} HELM_RELEASE=${HELM_RELEASE:-} RECONCILE=${RECONCILE:-false} TIMEOUT=${TIMEOUT:-300}

KS_RES=kustomizations.kustomize.toolkit.fluxcd.io
HR_RES=helmreleases.helm.toolkit.fluxcd.io
NAME_RE='^[a-z0-9]([-a-z0-9.]*[a-z0-9])?$' NS_RE='^[a-z0-9]([-a-z0-9]*[a-z0-9])?$'

[[ -n $DIGEST || -n $REVISION ]] || die "set digest or revision: without one there is nothing to wait for"
[[ -z $DIGEST || $DIGEST =~ ^sha256:[0-9a-f]{64}$ ]] || die "digest must be sha256:<64 hex digits>, not '$DIGEST'"
[[ -z $REVISION || $REVISION =~ ^[0-9a-f]{7,64}$ ]] || die "revision must be a commit id (hex), not '$REVISION'"
[[ $TIMEOUT =~ ^[0-9]+$ ]] || die "timeout must be seconds, not '$TIMEOUT'"
[[ $RECONCILE == true || $RECONCILE == false ]] || die "reconcile must be true or false, not '$RECONCILE'"

# split_ref [namespace/]name: REF_NS (flux-system when none is given) and REF_NAME; fails on anything else.
split_ref() {
  REF_NS=flux-system REF_NAME=$1
  if [[ $1 == */* ]]; then REF_NS=${1%%/*} REF_NAME=${1#*/}; fi
  [[ $REF_NS =~ $NS_RE && $REF_NAME =~ $NAME_RE ]]
}
split_ref "$KUSTOMIZATION" || die "kustomization must be [namespace/]name, not '$KUSTOMIZATION'"
KS_NS=$REF_NS KS_NAME=$REF_NAME HR_NS='' HR_NAME=''
if [[ -n $HELM_RELEASE ]]; then
  split_ref "$HELM_RELEASE" || die "helm-release must be [namespace/]name, not '$HELM_RELEASE'"
  HR_NS=$REF_NS HR_NAME=$REF_NAME
fi

command -v kubectl >/dev/null || tool_install kubectl
err=$(mktemp "${RUNNER_TEMP:?}/flux-wait.XXXXXX")
k() { kubectl --request-timeout=20s "$@" 2>"$err"; }
# kube_check WHAT: after a failed kubectl, dies on answers that won't fix themselves; otherwise sets why (the start of
# the error) for a retry. Call it in this shell, never inside $(...), where die would only end the subshell.
kube_check() {
  why=$(head -c 300 "$err" | tr '\n' ' ' | sed 's/ *$//')
  case $why in
    *'(Forbidden)'* | *forbidden*) die "$1: forbidden ($why): the kubeconfig's identity needs get on it (see deploy/flux-wait in the README)" ;;
    *'(NotFound)'*) die "$1: not found ($why)" ;;
    *"doesn't have a resource type"*) die "$1: Flux isn't installed in this cluster ($why)" ;;
    *Unauthorized* | *'must be logged in'*) die "$1: the cluster refused the kubeconfig's credentials ($why)" ;;
  esac
}

# Ask Flux to fetch the source and reconcile now, rather than at its next interval.
if [[ $RECONCILE == true ]]; then
  ks=$(k get "$KS_RES" "$KS_NAME" -n "$KS_NS" -o json) || { kube_check "kustomization $KS_NS/$KS_NAME"; die "kustomization $KS_NS/$KS_NAME: $why"; }
  read -r src_kind src_name src_ns <<<"$(jq -r --arg ns "$KS_NS" '.spec.sourceRef | "\(.kind) \(.name) \(.namespace // $ns)"' <<<"$ks")"
  case $src_kind in
    GitRepository) src_res=gitrepositories.source.toolkit.fluxcd.io ;;
    OCIRepository) src_res=ocirepositories.source.toolkit.fluxcd.io ;;
    Bucket) src_res=buckets.source.toolkit.fluxcd.io ;;
    *) die "kustomization $KS_NS/$KS_NAME: unknown source kind '$src_kind'" ;;
  esac
  now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  targets=("$src_res $src_ns $src_name" "$KS_RES $KS_NS $KS_NAME")
  [[ -z $HELM_RELEASE ]] || targets+=("$HR_RES $HR_NS $HR_NAME")
  for t in "${targets[@]}"; do
    read -r res ns name <<<"$t"
    k annotate --overwrite "$res" "$name" -n "$ns" "reconcile.fluxcd.io/requestedAt=$now" >/dev/null \
      || die "reconcile: annotating ${res%%.*}/$name in $ns failed ($(head -c 300 "$err" | tr '\n' ' ')): reconcile needs patch on it"
  done
  echo "Asked Flux to reconcile $src_kind $src_ns/$src_name, Kustomization $KS_NS/$KS_NAME${HELM_RELEASE:+ and HelmRelease $HR_NS/$HR_NAME}"
fi

# workloads KS HR: the Deployments, StatefulSets and DaemonSets they applied (their inventories; for a HelmRelease
# without one, older Flux, the objects helm-controller labelled), as a JSON array.
workloads() {
  local refs ns list out all='[]' sel target
  refs=$(jq -r '[.[]? | select(. != null) | .status.inventory.entries[]?.id | split("_")
           | select(length == 4 and .[2] == "apps" and (.[3] == "Deployment" or .[3] == "StatefulSet" or .[3] == "DaemonSet"))
           | "\(.[0]) \(.[3] | ascii_downcase)/\(.[1])"] | unique[]' <<<"[$1, $2]")
  while IFS= read -r ns; do
    [[ -n $ns ]] || continue
    list=$(awk -v n="$ns" '$1 == n { print $2 }' <<<"$refs" | tr '\n' ' ')
    # shellcheck disable=SC2086  # one argument per workload
    out=$(k get $list -n "$ns" --ignore-not-found -o json) || return 1
    all=$(jq -c --argjson a "$all" '$a + (if . == null then [] elif .kind == "List" then .items else [.] end)' <<<"${out:-null}")
  done <<<"$(cut -d' ' -f1 <<<"$refs" | sort -u)"
  if [[ $2 != null ]] && jq -e '.status.inventory == null' <<<"$2" >/dev/null; then
    target=$(jq -r '.spec.targetNamespace // .metadata.namespace' <<<"$2")
    sel="helm.toolkit.fluxcd.io/name=$HR_NAME,helm.toolkit.fluxcd.io/namespace=$HR_NS"
    out=$(k get deployments,statefulsets,daemonsets -n "$target" -l "$sel" -o json) || return 1
    all=$(jq -c --argjson a "$all" '$a + .items' <<<"$out")
  fi
  printf '%s' "$all"
}

started=$(date -u +%Y-%m-%dT%H:%M:%SZ)  # Flux's timestamps are RFC 3339 UTC, so they compare as strings
deadline=$((SECONDS + TIMEOUT)) state='no answer yet' rev0='' first=true
while :; do
  hr=null
  if ks=$(k get "$KS_RES" "$KS_NAME" -n "$KS_NS" -o json) \
    && { [[ -z $HELM_RELEASE ]] || hr=$(k get "$HR_RES" "$HR_NAME" -n "$HR_NS" -o json); } \
    && wl=$(workloads "$ks" "$hr"); then
    # The revision Flux had applied when we began: a different one applied later holds our commit, which
    # deploy/manifests pushed before this wait started (Flux may skip straight to a newer commit).
    if [[ $first == true ]]; then rev0=$(jq -r '.status.lastAppliedRevision // ""' <<<"$ks") first=false; fi
    out=$(jq -nr --argjson ks "$ks" --argjson hr "$hr" --argjson wl "$wl" --arg d "$DIGEST" --arg r "$REVISION" \
      --arg rev0 "$rev0" --arg t0 "$started" '
      def cond($o; $t): [($o.status.conditions // [])[] | select(.type == $t)][0] // {};
      def hex: (. // "") | split("@") | last | split(":") | last | split("/") | last;  # main@sha1:<id>, main/<id>
      def current($o): ($o.status.observedGeneration // -1) == $o.metadata.generation;
      def images($w): [$w.spec.template.spec | (.containers // [])[], (.initContainers // [])[] | .image];
      def replicas($w): $w.spec.replicas // 1;
      def done($w): ($w.status.observedGeneration // -1) >= $w.metadata.generation and
        (if $w.kind == "DaemonSet" then
           ($w.status.updatedNumberScheduled // 0) == $w.status.desiredNumberScheduled
           and ($w.status.numberAvailable // 0) == $w.status.desiredNumberScheduled
         elif $w.kind == "StatefulSet" then
           ($w.status.updatedReplicas // 0) == replicas($w) and ($w.status.readyReplicas // 0) == replicas($w)
           and ($w.spec.updateStrategy.type == "OnDelete" or $w.status.currentRevision == $w.status.updateRevision)
         else
           ($w.status.updatedReplicas // 0) == replicas($w) and ($w.status.availableReplicas // 0) == replicas($w)
           and ($w.status.replicas // 0) == replicas($w)
         end);
      def stuck($w): ($w.status.observedGeneration // -1) >= $w.metadata.generation
        and any(($w.status.conditions // [])[]; .type == "Progressing" and .status == "False" and .reason == "ProgressDeadlineExceeded");
      ($ks.status.lastAppliedRevision // "") as $applied_full | ($applied_full | hex) as $applied
      | ($ks.status.lastAttemptedRevision | hex) as $attempted
      | cond($ks; "Ready") as $kr
      # This deploy is applied once Flux applied this commit, or another one after the wait began.
      | ($r == "" or ($applied != "" and ($applied | startswith($r))) or ($rev0 != "" and $applied_full != $rev0)) as $ours
      | ($kr.status == "True" and current($ks)) as $ks_ready
      | (if $hr == null then {ok: true, state: ""} else
          cond($hr; "Ready") as $hrr | (($hr.status.history // [])[0] // {}) as $h | ($h.chartVersion // "") as $cv
          # A chart built from each commit (reconcileStrategy Revision) carries the commit in its version.
          | (($d != "") or ($cv | contains("+") | not) or ($r != "" and ($cv | contains("+" + $r[0:12])))
             or (($h.lastDeployed // "") >= $t0)) as $hr_ours
          | {ok: ($hrr.status == "True" and current($hr) and $hr_ours),
             failed: (if cond($hr; "Stalled").status == "True" then "HelmRelease stalled: \(cond($hr; "Stalled").message // "")"
                      elif current($hr) and ($hrr.reason == "RollbackSucceeded" or $hrr.reason == "UninstallSucceeded")
                        then "HelmRelease \($hrr.reason): \($hrr.message // "")"
                      else null end),
             state: " helmrelease=\($hrr.status // "?")/\($hrr.reason // "?") chart=\($cv)"} end) as $hrs
      | ($d == "" or any($wl[]; any(images(.)[]; contains($d)))) as $image
      | ([$wl[] | select(done(.))] | length) as $n_done
      | ([$wl[] | select(stuck(.)) | "\(.kind)/\(.metadata.name)"] | join(",")) as $stuck
      | (if $r != "" and ($attempted | startswith($r)) and $kr.status == "False"
              and ($kr.reason == "BuildFailed" or $kr.reason == "ReconciliationFailed" or $kr.reason == "HealthCheckFailed" or $kr.reason == "PruneFailed")
           then "failed:\($kr.reason)"
         elif cond($ks; "Stalled").status == "True" then "failed:Stalled"
         elif $hrs.failed != null then "failed:\($hrs.failed | gsub("\\s+"; " ") | .[0:200])"
         elif $ours and $ks_ready and $hrs.ok and $image and $n_done == ($wl | length) then "ok"
         elif $ours and $ks_ready and $stuck != "" then "failed:ProgressDeadlineExceeded(\($stuck))"
         else "wait" end)
      + "\t" + "kustomization=\($kr.status // "?")/\($kr.reason // "?") applied=\($applied[0:12]) this-deploy=\($ours)"
      + $hrs.state + " workloads=\($n_done)/\($wl | length) image=\($image)"
      + (if $kr.status == "False" and $kr.message then " message=\"\($kr.message | gsub("\\s+"; " ") | .[0:200])\"" else "" end)')
    IFS=$'\t' read -r verdict state <<<"$out"
    echo "$KS_NS/$KS_NAME: $state"
    case $verdict in
      ok)
        rev=$(jq -r '.status.lastAppliedRevision // "" | split("@") | last | split(":") | last | split("/") | last' <<<"$ks")
        echo "revision=$rev" >>"$GITHUB_OUTPUT"
        echo "### Flux: $KS_NS/$KS_NAME${HELM_RELEASE:+ and $HR_NS/$HR_NAME} applied and rolled out at \`${rev:0:12}\`" >>"$GITHUB_STEP_SUMMARY"
        exit 0 ;;
      failed:*) die "$KS_NS/$KS_NAME: ${verdict#failed:} ($state)" ;;
    esac
  else
    kube_check "Flux objects of $KS_NS/$KS_NAME"
    state="API error: $why"
    echo "$KS_NS/$KS_NAME: $state"
  fi
  ((SECONDS < deadline)) || die "$KS_NS/$KS_NAME not applied and rolled out on ${DIGEST:-$REVISION} after ${TIMEOUT}s; last: $state"
  sleep 5
done
