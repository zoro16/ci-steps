#!/usr/bin/env bash
# Poll a Flux Kustomization until this deploy is applied and its workloads have rolled out on the digest, or it fails.
# Follows what its inventory lists: the Kustomizations and HelmReleases it applies (and theirs, a few levels down), and
# their Deployments, StatefulSets and DaemonSets. Reads Flux's objects with kubectl (the job's kubeconfig): get on them,
# and on the workloads, is enough; RECONCILE=true also annotates the source, the Kustomization and HELM_RELEASE, which
# needs get and patch (kubectl reads an object before it patches it).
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
# JSON goes through files: one command-line argument is capped at 128 KiB on Linux, which a large inventory passes.
tmp=$(mktemp -d "${RUNNER_TEMP:?}/flux-wait.XXXXXX") && trap 'rm -rf "$tmp"' EXIT
err=$tmp/err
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
      || die "reconcile: annotating ${res%%.*}/$name in $ns failed ($(head -c 300 "$err" | tr '\n' ' ')): reconcile needs get and patch on it"
  done
  echo "Asked Flux to reconcile $src_kind $src_ns/$src_name, Kustomization $KS_NS/$KS_NAME${HELM_RELEASE:+ and HelmRelease $HR_NS/$HR_NAME}"
fi

# inventory FILE: "namespace name Kind" for the Kustomizations, HelmReleases, Deployments, StatefulSets and
# DaemonSets listed in the inventories of the objects in FILE (a JSON array).
inventory() {
  jq -r '.[] | .status.inventory.entries[]?.id | split("_") | select(length == 4)
    | select((.[2] == "kustomize.toolkit.fluxcd.io" and .[3] == "Kustomization") or (.[2] == "helm.toolkit.fluxcd.io" and .[3] == "HelmRelease")
             or (.[2] == "apps" and (.[3] == "Deployment" or .[3] == "StatefulSet" or .[3] == "DaemonSet")))
    | "\(.[0]) \(.[1]) \(.[3])"' "$1"
}
# append FILE OBJ_FILE: adds the object in OBJ_FILE (a List's items, or nothing for an empty file) to the array in FILE.
append() {
  jq -c --slurpfile o "$2" '. + ($o | if length == 0 then [] else .[0] | if .kind == "List" then .items else [.] end end)' "$1" >"$tmp/append"
  mv "$tmp/append" "$1"
}
# collect: from $tmp/ks.json (the Kustomization) and $tmp/hr.json (HELM_RELEASE, or null), writes $tmp/kids.json (the
# Kustomizations it applies, a few levels down), $tmp/hrs.json (HELM_RELEASE, then the HelmReleases they apply) and
# $tmp/wl.json (the workloads of all of them). Returns 1 when kubectl fails ($err says why).
collect() {
  local seen level=0 ns name kind res list
  printf '[]' >"$tmp/kids.json" && printf '[]' >"$tmp/wl.json" && : >"$tmp/refs"
  jq -c 'if . == null then [] else [.] end' "$tmp/hr.json" >"$tmp/hrs.json"
  jq -c --slurpfile hrs "$tmp/hrs.json" '[.] + $hrs[0]' "$tmp/ks.json" >"$tmp/level.json"
  seen=" Kustomization/$KS_NS/$KS_NAME ${HR_NAME:+HelmRelease/$HR_NS/$HR_NAME }"
  while ((level < 5)) && [[ $(jq length "$tmp/level.json") != 0 ]]; do
    level=$((level + 1))
    printf '[]' >"$tmp/next.json"
    while read -r ns name kind; do
      [[ -n $kind ]] || continue
      case $kind in
        Deployment) echo "$ns deployment/$name" >>"$tmp/refs"; continue ;;
        StatefulSet) echo "$ns statefulset/$name" >>"$tmp/refs"; continue ;;
        DaemonSet) echo "$ns daemonset/$name" >>"$tmp/refs"; continue ;;
        Kustomization) res=$KS_RES ;;
        *) res=$HR_RES ;;
      esac
      [[ $seen != *" $kind/$ns/$name "* ]] || continue
      seen+="$kind/$ns/$name "
      k get "$res" "$name" -n "$ns" --ignore-not-found -o json >"$tmp/obj.json" || return 1
      if [[ $kind == Kustomization ]]; then append "$tmp/kids.json" "$tmp/obj.json"; else append "$tmp/hrs.json" "$tmp/obj.json"; fi
      append "$tmp/next.json" "$tmp/obj.json"
    done <<<"$(inventory "$tmp/level.json")"
    mv "$tmp/next.json" "$tmp/level.json"
  done
  while IFS= read -r ns; do
    [[ -n $ns ]] || continue
    list=$(awk -v n="$ns" '$1 == n { print $2 }' "$tmp/refs" | sort -u | tr '\n' ' ')
    # shellcheck disable=SC2086  # one argument per workload
    k get $list -n "$ns" --ignore-not-found -o json >"$tmp/obj.json" || return 1
    append "$tmp/wl.json" "$tmp/obj.json"
  done <<<"$(cut -d' ' -f1 "$tmp/refs" | sort -u)"
  # A HelmRelease without an inventory (older Flux): the objects helm-controller labelled.
  while read -r ns name target; do
    [[ -n $target ]] || continue
    k get deployments,statefulsets,daemonsets -n "$target" -l "helm.toolkit.fluxcd.io/name=$name,helm.toolkit.fluxcd.io/namespace=$ns" -o json >"$tmp/obj.json" || return 1
    append "$tmp/wl.json" "$tmp/obj.json"
  done <<<"$(jq -r '.[] | select(.status.inventory == null) | "\(.metadata.namespace) \(.metadata.name) \(.spec.targetNamespace // .metadata.namespace)"' "$tmp/hrs.json")"
}
# What helm-controller last attempted for each HelmRelease: a failure counts for this deploy only if it comes from an
# attempt made after the wait began, or from this commit's chart.
attempts() {
  jq -c '[.[] | {key: "\(.metadata.namespace)/\(.metadata.name)",
    value: (.status | "\(.lastAttemptedRevision // "")|\(.lastAttemptedGeneration // "")|\(.lastAttemptedConfigDigest // "")|\(.lastAttemptedValuesChecksum // "")")}]
    | from_entries' "$1"
}

started=$(date -u +%Y-%m-%dT%H:%M:%SZ)  # Flux's timestamps are RFC 3339 UTC, so they compare as strings
deadline=$((SECONDS + TIMEOUT)) state='no answer yet' rev0='' first=true
while :; do
  if k get "$KS_RES" "$KS_NAME" -n "$KS_NS" -o json >"$tmp/ks.json" \
    && if [[ -n $HELM_RELEASE ]]; then k get "$HR_RES" "$HR_NAME" -n "$HR_NS" -o json >"$tmp/hr.json"; else echo null >"$tmp/hr.json"; fi \
    && collect; then
    # The revision Flux had applied when we began: a different one applied later holds our commit, which
    # deploy/manifests pushed before this wait started (Flux may skip straight to a newer commit).
    if [[ $first == true ]]; then
      rev0=$(jq -r '.status.lastAppliedRevision // ""' "$tmp/ks.json") first=false
      attempts "$tmp/hrs.json" >"$tmp/hr0.json"
    fi
    attempts "$tmp/hrs.json" >"$tmp/hr1.json"
    out=$(jq -nr --slurpfile ks "$tmp/ks.json" --slurpfile kids "$tmp/kids.json" --slurpfile hrs "$tmp/hrs.json" \
      --slurpfile wl "$tmp/wl.json" --slurpfile hr0 "$tmp/hr0.json" --slurpfile hr1 "$tmp/hr1.json" \
      --arg d "$DIGEST" --arg r "$REVISION" --arg rev0 "$rev0" --arg t0 "$started" '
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
      def src($o): $o.spec.sourceRef | "\(.kind)/\(.namespace // $o.metadata.namespace)/\(.name)";
      def failure($c): $c.status == "False" and any(["BuildFailed", "ReconciliationFailed", "HealthCheckFailed", "PruneFailed"][]; . == $c.reason);
      def msg($c): if $c.message then " message=\"\($c.message | gsub("\\s+"; " ") | .[0:200])\"" else "" end;
      def name($o): "\($o.metadata.namespace)/\($o.metadata.name)";
      $ks[0] as $ks | $kids[0] as $kids | $hrs[0] as $hrs | $wl[0] as $wl | $hr0[0] as $hr0 | $hr1[0] as $hr1
      | ($ks.status.lastAppliedRevision // "") as $applied_full | ($applied_full | hex) as $applied
      | ($ks.status.lastAttemptedRevision | hex) as $attempted
      | cond($ks; "Ready") as $kr
      # This deploy is applied once Flux applied this commit, or another one after the wait began. That one may be older
      # than ours: only a digest shows that our change is in it.
      | ($r == "" or ($applied != "" and ($applied | startswith($r))) or ($d != "" and $rev0 != "" and $applied_full != $rev0)) as $ours
      | ($kr.status == "True" and current($ks)) as $ks_ready
      # The Kustomizations it applies: Ready, and on the same commit when they read the same source.
      | [$kids[] | . as $c | cond($c; "Ready") as $cr | (src($c) == src($ks)) as $same
          | {name: name($c), state: "\($cr.status // "?")/\($cr.reason // "?")", msg: msg($cr),
             ok: ($cr.status == "True" and current($c) and (($same | not) or ($c.status.lastAppliedRevision | hex) == $applied)),
             failed: (if cond($c; "Stalled").status == "True" then "Stalled"
                      elif $same and $ours and $applied != "" and ($c.status.lastAttemptedRevision | hex) == $applied and failure($cr) then $cr.reason
                      else null end)}] as $kid
      | [$hrs[] | . as $h | name($h) as $n | cond($h; "Ready") as $hrr
          | ((($h.status.history // []) | max_by(.version // 0)) // {}) as $last | ($last.chartVersion // "") as $cv
          # helm-controller tried something for this deploy: after the wait began, or the chart of this commit.
          | (($hr1[$n] != ($hr0[$n] // null))
             or ($r != "" and (($h.status.lastAttemptedRevision // "") | contains("+" + $r[0:12])))) as $mine
          # A chart built from each commit (reconcileStrategy Revision) carries the commit in its version.
          | (($d != "") or ($cv | contains("+") | not) or ($r != "" and ($cv | contains("+" + $r[0:12])))
             or (($last.lastDeployed // "") >= $t0)) as $hr_ours
          | {name: $n, state: "\($hrr.status // "?")/\($hrr.reason // "?") chart=\($cv)",
             ok: ($hrr.status == "True" and current($h) and $hr_ours),
             failed: (if $mine and cond($h; "Stalled").status == "True" then "stalled: \(cond($h; "Stalled").message // "")"
                      elif $mine and current($h) and ($hrr.reason == "RollbackSucceeded" or $hrr.reason == "UninstallSucceeded")
                        then "\($hrr.reason): \($hrr.message // "")"
                      else null end)}] as $hr
      | ($d == "" or any($wl[]; any(images(.)[]; contains($d)))) as $image
      | ([$wl[] | select(done(.))] | length) as $n_done
      | ([$wl[] | select(stuck(.)) | "\(.kind)/\(.metadata.name)"] | join(",")) as $stuck
      | ([$kid[] | select(.failed != null)][0]) as $kf | ([$hr[] | select(.failed != null)][0]) as $hf
      | (if $r != "" and ($attempted | startswith($r)) and failure($kr) then "failed:\($kr.reason)"
         elif cond($ks; "Stalled").status == "True" then "failed:Stalled"
         elif $kf != null then "failed:Kustomization \($kf.name) \($kf.failed)"
         elif $hf != null then "failed:HelmRelease \($hf.name) \($hf.failed | gsub("\\s+"; " ") | .[0:200])"
         elif $ours and $ks_ready and all($kid[]; .ok) and all($hr[]; .ok) and $image and $n_done == ($wl | length) then "ok"
         elif $ours and $ks_ready and $stuck != "" then "failed:ProgressDeadlineExceeded(\($stuck))"
         else "wait" end)
      + "\t" + "kustomization=\($kr.status // "?")/\($kr.reason // "?") applied=\($applied[0:12]) this-deploy=\($ours)"
      + (if ($kid | length) == 0 then "" else " kustomizations=\([$kid[] | select(.ok)] | length)/\($kid | length)"
           + ([$kid[] | select(.ok | not)][0] | if . == null then "" else " [\(.name) \(.state)\(.msg)]" end) end)
      + (if ($hr | length) == 0 then "" else " helmreleases=\([$hr[] | select(.ok)] | length)/\($hr | length)"
           + (([$hr[] | select(.ok | not)][0] // (if ($hr | length) == 1 then $hr[0] else null end))
              | if . == null then "" else " [\(.name) \(.state)]" end) end)
      + " workloads=\($n_done)/\($wl | length) image=\($image)"
      + (if $kr.status == "False" then msg($kr) else "" end)')
    IFS=$'\t' read -r verdict state <<<"$out"
    echo "$KS_NS/$KS_NAME: $state"
    case $verdict in
      ok)
        rev=$(jq -r '.status.lastAppliedRevision // "" | split("@") | last | split(":") | last | split("/") | last' "$tmp/ks.json")
        echo "revision=$rev" >>"$GITHUB_OUTPUT"
        echo "### Flux: $KS_NS/$KS_NAME applied and rolled out at \`${rev:0:12}\` ($(jq -r '[.[] | "\(.metadata.namespace)/\(.metadata.name)"] | if length == 0 then "no HelmRelease" else "HelmRelease " + join(", ") end' "$tmp/hrs.json"))" >>"$GITHUB_STEP_SUMMARY"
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
