#!/usr/bin/env bash
# deploy/flux-wait against a fake kubectl that replays frames of Flux and workload JSON, one frame per poll: when this
# deploy counts as applied, when it fails early or waits, HelmReleases, Kustomizations that apply Kustomizations,
# kubectl errors, reconcile, and inputs.
set -euo pipefail
cd "$(dirname "$0")/.."
root=$PWD
t=$(mktemp -d) && trap 'rm -rf "$t"' EXIT
fails=0 n=0
pass() { n=$((n + 1)); echo "ok: $1"; }
fail() { n=$((n + 1)); fails=$((fails + 1)); echo "FAIL: $1"; }

R=1111111111111111111111111111111111111111 OLD=0000000000000000000000000000000000000000 NEW=2222222222222222222222222222222222222222
D=sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
OTHER=sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb

# The fake kubectl. Each get of the Kustomization flux-system/app starts the next poll (frames/<poll>/); files a frame
# leaves out come from the latest earlier frame. ks.json is flux-system/app, ks-<ns>-<name>.json another Kustomization,
# hr-<ns>-<name>.json a HelmRelease (default hr.json), wl.json the workloads (an array). frames/<poll>/error is the
# stderr of that poll's first call (then exit 1).
mkdir -p "$t/bin"
cat >"$t/bin/kubectl" <<'EOF'
#!/usr/bin/env bash
set -eu
d=$FAKE_DIR
echo "$*" >>"$d/calls"
[ "$(wc -l <"$d/calls")" -le 400 ] || { echo "error: You must be logged in to the server (Unauthorized)" >&2; exit 1; }
ns='' sel='' ignore=false pos=()
while [ $# -gt 0 ]; do
  case $1 in
    --request-timeout=* | --overwrite) ;;
    --ignore-not-found) ignore=true ;;
    -n) ns=$2; shift ;;
    -l) sel=$2; shift ;;
    -o) shift ;;
    *) pos+=("$1") ;;
  esac
  shift
done
poll=$(cat "$d/poll" 2>/dev/null || echo 0)
frame() { local p=$poll; while [ "$p" -ge 1 ]; do [ -f "$d/frames/$p/$1" ] && { cat "$d/frames/$p/$1"; return 0; }; p=$((p - 1)); done; return 1; }
serve() {  # FILE: the object, or nothing (--ignore-not-found) or NotFound when no frame has it
  frame "$1" && return 0
  $ignore || { echo "Error from server (NotFound): ${pos[1]} \"${pos[2]}\" not found" >&2; exit 1; }
}
case ${pos[0]} in
  annotate)
    [ ! -f "$d/forbid-annotate" ] || { echo "Error from server (Forbidden): ${pos[1]} \"${pos[2]}\" is forbidden: cannot patch" >&2; exit 1; }
    exit 0 ;;
  get) ;;
  *) echo "fake kubectl: no ${pos[0]}" >&2; exit 2 ;;
esac
case ${pos[1]} in
  kustomizations.kustomize.toolkit.fluxcd.io)
    if [ "$ns/${pos[2]}" = flux-system/app ]; then
      poll=$((poll + 1)); echo "$poll" >"$d/poll"
      if [ -f "$d/frames/$poll/error" ] && [ ! -f "$d/frames/$poll/error.done" ]; then
        touch "$d/frames/$poll/error.done"; cat "$d/frames/$poll/error" >&2; exit 1
      fi
      serve ks.json
    else serve "ks-$ns-${pos[2]}.json"; fi
    exit 0 ;;
  helmreleases.helm.toolkit.fluxcd.io) frame "hr-$ns-${pos[2]}.json" || serve hr.json; exit 0 ;;
esac
if [ -n "$sel" ]; then  # deployments,statefulsets,daemonsets -l k=v,k=v
  { frame wl.json || echo '[]'; } | jq --arg ns "$ns" --arg sel "$sel" '{kind: "List", items: [.[]? | select(.metadata.namespace == $ns)
    | select(. as $w | all($sel | split(",")[] | split("="); $w.metadata.labels[.[0]] == .[1]))]}'
  exit 0
fi
want=$(printf '%s\n' "${pos[@]:1}" | jq -R . | jq -sc .)
{ frame wl.json || echo '[]'; } | jq --arg ns "$ns" --argjson want "$want" '[.[]? | . as $w | select($w.metadata.namespace == $ns
  and ($want | index("\($w.kind | ascii_downcase)/\($w.metadata.name)")))] as $f
  | if ($want | length) == 1 then ($f[0] // empty) else {kind: "List", items: $f} end'
EOF
printf '#!/bin/sh\nexit 0\n' >"$t/bin/sleep"
chmod +x "$t/bin/kubectl" "$t/bin/sleep"

# kust NAME APPLIED ATTEMPTED READY REASON [GEN OBSERVED] [INVENTORY-ID...]: a Kustomization in flux-system that reads
# GitRepository $SRC (default manifests), with revisions as Flux writes them.
SRC=manifests
kust() {
  local ids; ids=$(printf '%s\n' "${@:8}" | jq -R 'select(. != "") | {id: ., v: "v1"}' | jq -sc .)
  jq -nc --arg n "$1" --arg a "$2" --arg at "$3" --arg s "$4" --arg r "$5" --argjson g "${6:-2}" --argjson o "${7:-2}" \
    --argjson ids "$ids" --arg src "$SRC" '
    {metadata: {name: $n, namespace: "flux-system", generation: $g},
     spec: {sourceRef: {kind: "GitRepository", name: $src}},
     status: {observedGeneration: $o, lastAppliedRevision: (if $a == "" then null else "main@sha1:\($a)" end),
              lastAttemptedRevision: "main@sha1:\($at)", inventory: {entries: $ids},
              conditions: [{type: "Ready", status: $s, reason: $r, message: "\($r) message"}]}}'
}
# ks APPLIED ATTEMPTED READY REASON [GEN OBSERVED] [INVENTORY-ID...]: the Kustomization flux-system/app.
ks() { kust app "$@"; }
# deploy NAME IMAGE UPDATED AVAILABLE [REPLICAS-NOW] [STUCK]: a one-replica Deployment in namespace apps.
deploy() {
  jq -nc --arg n "$1" --arg i "$2" --argjson u "$3" --argjson a "$4" --argjson r "${5:-1}" --arg stuck "${6:-}" '
    {kind: "Deployment", metadata: {name: $n, namespace: "apps", generation: 3, labels: {"helm.toolkit.fluxcd.io/name": "web", "helm.toolkit.fluxcd.io/namespace": "apps"}},
     spec: {replicas: 1, template: {spec: {containers: [{name: "c", image: "registry/app@\($i)"}]}}},
     status: {observedGeneration: 3, updatedReplicas: $u, availableReplicas: $a, replicas: $r,
              conditions: (if $stuck == "" then [] else [{type: "Progressing", status: "False", reason: "ProgressDeadlineExceeded"}] end)}}'
}
# hr READY REASON [JSON]: the HelmRelease apps/web, merged (jq *) with JSON; {"stalled": true} adds Stalled=True.
hr() {
  local x=${3:-}
  [[ -n $x ]] || x='{}'
  jq -nc --arg s "$1" --arg r "$2" --argjson x "$x" '
    {metadata: {name: "web", namespace: "apps", generation: 5}, spec: {},
     status: {observedGeneration: 5, lastAttemptedGeneration: 5, lastAttemptedRevision: "1.0.0",
              history: [{version: 1, chartVersion: "1.0.0", lastDeployed: "2000-01-01T00:00:00Z"}],
              inventory: {entries: [{id: "apps_web_apps_Deployment", v: "v1"}]},
              conditions: ([{type: "Ready", status: $s, reason: $r, message: "\($r) message"}]
                + (if $x.stalled then [{type: "Stalled", status: "True", reason: "RetriesExceeded", message: "upgrade retries exhausted"}] else [] end))}}
    * ($x | del(.stalled))'
}
# frame POLL FILE JSON...: what the fake kubectl serves from that poll on (wl.json takes several objects: an array).
frame() { local p=$1 f=$2; shift 2; mkdir -p "$t/c/frames/$p"; if [[ $f == wl.json ]]; then printf '%s\n' "$@" | jq -sc . >"$t/c/frames/$p/$f"; else printf '%s\n' "$1" >"$t/c/frames/$p/$f"; fi; }
new_case() { rm -rf "$t/c" && mkdir -p "$t/c/frames" "$t/c/rt" && : >"$t/c/calls" && : >"$t/c/out" && SRC=manifests; }
# run VAR=VALUE...: deploy/flux-wait with those inputs; output in $t/c/log, outputs in $t/c/out.
run() {
  env -i PATH="$t/bin:$PATH" HOME="$t" RUNNER_TEMP="$t/c/rt" GITHUB_OUTPUT="$t/c/out" GITHUB_STEP_SUMMARY=/dev/null \
    CI_STEPS_NO_JQ_FETCH=1 FAKE_DIR="$t/c" KUSTOMIZATION=flux-system/app TIMEOUT=60 "$@" "$BASH" "$root/deploy/flux-wait/wait.sh" >"$t/c/log" 2>&1
}
out() { sed -n "s/^$1=//p" "$t/c/out"; }
said() { grep -q -- "$1" "$t/c/log"; }
polls() { cat "$t/c/poll" 2>/dev/null || echo 0; }
dep=apps_app_apps_Deployment hrid=apps_web_helm.toolkit.fluxcd.io_HelmRelease kid=flux-system_child_kustomize.toolkit.fluxcd.io_Kustomization

# --- when this deploy counts as applied
new_case
frame 1 ks.json "$(ks $OLD $OLD True ReconciliationSucceeded 2 2 $dep)"; frame 1 wl.json "$(deploy app $OTHER 1 1)"
frame 2 ks.json "$(ks $R $R True ReconciliationSucceeded 2 2 $dep)"; frame 2 wl.json "$(deploy app $D 1 0 2)"
frame 3 wl.json "$(deploy app $D 1 1)"
if run REVISION=$R DIGEST=$D && [[ $(out revision) == "$R" && $(polls) == 3 ]]; then pass "this commit applied, then the rollout on the digest finished: done at the third poll"
else fail "applied then rolled out: $(tail -3 "$t/c/log"), polls $(polls)"; fi

new_case
frame 1 ks.json "$(ks $OLD $OLD True ReconciliationSucceeded 2 2 $dep)"; frame 1 wl.json "$(deploy app $OTHER 1 1)"
frame 2 ks.json "$(ks $NEW $NEW True ReconciliationSucceeded 2 2 $dep)"; frame 2 wl.json "$(deploy app $D 1 1)"
if run REVISION=$R DIGEST=$D && [[ $(out revision) == "$NEW" ]]; then pass "Flux skipped to a newer commit after the wait began: that counts (revision output is the newer one)"
else fail "newer commit: $(tail -3 "$t/c/log")"; fi
rm -f "$t/c/poll"  # from the first frame again: the newer commit comes after the wait began
if run REVISION=$R DIGEST='' TIMEOUT=1 || ! said 'this-deploy=false'; then fail "another commit without a digest must not count: $(tail -2 "$t/c/log")"
else pass "without a digest it doesn't: that commit may be older than this one"; fi

new_case
frame 1 ks.json "$(ks $R $R True ReconciliationSucceeded 2 2 $dep)"; frame 1 wl.json "$(deploy app $D 1 1)"
if run REVISION=${R:0:7} DIGEST=$D && [[ $(polls) == 1 ]]; then pass "already applied when the wait began, and a short commit id matches"
else fail "already applied: $(tail -3 "$t/c/log")"; fi

new_case
frame 1 ks.json "$(ks $OLD $OLD True ReconciliationSucceeded 2 2 $dep)"; frame 1 wl.json "$(deploy app $D 1 1)"
if run REVISION=$R DIGEST=$D TIMEOUT=0 || ! said 'not applied and rolled out'; then fail "an older commit with the digest already running must not count: $(tail -2 "$t/c/log")"
else pass "the digest alone doesn't count while the Kustomization is still on an older commit"; fi

new_case
frame 1 ks.json "$(ks $OLD $OLD True ReconciliationSucceeded 2 2 $dep)"; frame 1 wl.json "$(deploy app $D 1 1)"
if run DIGEST=$D && [[ $(polls) == 1 ]]; then pass "without a revision, the digest rolled out is enough"; else fail "digest only: $(tail -3 "$t/c/log")"; fi

new_case
frame 1 ks.json "$(ks $R $R True ReconciliationSucceeded 3 2 $dep)"; frame 1 wl.json "$(deploy app $D 1 1)"
frame 2 ks.json "$(ks $R $R True ReconciliationSucceeded 3 3 $dep)"
if run REVISION=$R DIGEST=$D && [[ $(polls) == 2 ]]; then pass "a Kustomization whose spec changed counts once Flux has observed it"; else fail "observedGeneration: $(tail -3 "$t/c/log")"; fi

new_case
frame 1 ks.json "$(ks $R $R True ReconciliationSucceeded 2 2 $dep apps_other_apps_Deployment)"
frame 1 wl.json "$(deploy app $D 1 1)" "$(deploy other $OTHER 0 0)"
frame 2 wl.json "$(deploy app $D 1 1)" "$(deploy other $OTHER 1 1)"
if run REVISION=$R DIGEST=$D && [[ $(polls) == 2 ]]; then pass "every workload of the Kustomization must have rolled out, not just the one on the digest"
else fail "all workloads: $(tail -3 "$t/c/log")"; fi

new_case
frame 1 ks.json "$(ks $R $R True ReconciliationSucceeded 2 2 apps_db_apps_StatefulSet apps_agent_apps_DaemonSet)"
sts() { jq -nc --arg cur "$1" '{kind: "StatefulSet", metadata: {name: "db", namespace: "apps", generation: 1}, spec: {replicas: 2, template: {spec: {containers: [{image: "db@'"$D"'"}]}}},
  status: {observedGeneration: 1, updatedReplicas: 2, readyReplicas: 2, currentRevision: $cur, updateRevision: "db-2"}}'; }
ds='{"kind":"DaemonSet","metadata":{"name":"agent","namespace":"apps","generation":1},"spec":{"template":{"spec":{"containers":[{"image":"agent:1"}]}}},"status":{"observedGeneration":1,"desiredNumberScheduled":3,"updatedNumberScheduled":3,"numberAvailable":3}}'
frame 1 wl.json "$(sts db-1)" "$ds"; frame 2 wl.json "$(sts db-2)" "$ds"
if run REVISION=$R DIGEST=$D && [[ $(polls) == 2 ]]; then pass "StatefulSets count once on their update revision, DaemonSets once every node runs the update"
else fail "StatefulSet/DaemonSet: $(tail -3 "$t/c/log")"; fi

# --- failing early, or waiting
new_case
frame 1 ks.json "$(ks $OLD $R False BuildFailed 2 2 $dep)"; frame 1 wl.json "$(deploy app $OTHER 1 1)"
if run REVISION=$R DIGEST=$D || ! said 'BuildFailed' || [[ $(polls) != 1 ]]; then fail "a build failure of this commit must fail at once: $(tail -2 "$t/c/log")"
else pass "Flux failing to build this commit fails at once, with its message"; fi

new_case
frame 1 ks.json "$(ks $OLD $OLD False BuildFailed 2 2 $dep)"; frame 1 wl.json "$(deploy app $OTHER 1 1)"
if run REVISION=$R DIGEST=$D TIMEOUT=0 || ! said 'not applied and rolled out'; then fail "an older commit's failure must not fail this deploy: $(tail -2 "$t/c/log")"
else pass "a failure of an older commit waits (Flux hasn't tried this one yet)"; fi

new_case
frame 1 ks.json "$(ks $R $R True ReconciliationSucceeded 2 2 $dep)"; frame 1 wl.json "$(deploy app $D 0 0 1 stuck)"
if run REVISION=$R DIGEST=$D || ! said 'ProgressDeadlineExceeded(Deployment/app)'; then fail "a stuck rollout must fail: $(tail -2 "$t/c/log")"
else pass "a workload past its progress deadline on this deploy fails at once"; fi

new_case
frame 1 ks.json "$(ks $R $R True ReconciliationSucceeded 2 2 $dep)"; frame 1 wl.json "$(deploy app $D 0 0)"
if run REVISION=$R DIGEST=$D TIMEOUT=0 || ! said "on $D after 0s"; then fail "an unfinished rollout must time out: $(tail -2 "$t/c/log")"
else pass "a rollout that hasn't finished by the timeout fails, naming what it waited for"; fi

new_case
frame 1 ks.json "$(ks $R $R True ReconciliationSucceeded 2 2)"
if run REVISION=$R DIGEST=$D TIMEOUT=0; then fail "no workload on the digest must not pass"; else pass "a Kustomization with no workload on the digest doesn't pass"; fi

# --- HelmRelease
new_case
frame 1 ks.json "$(ks $R $R True ReconciliationSucceeded 2 2 $hrid)"
# The digest already runs (an earlier deploy): only helm-controller observing the new generation can end the wait.
frame 1 hr.json "$(hr True UpgradeSucceeded '{"metadata": {"generation": 6}}')"; frame 1 wl.json "$(deploy web $D 1 1)"
frame 2 hr.json "$(hr True UpgradeSucceeded '{"metadata": {"generation": 6}, "status": {"observedGeneration": 6}}')"
if run REVISION=$R DIGEST=$D HELM_RELEASE=apps/web && [[ $(polls) == 2 ]]; then pass "HelmRelease: waits until helm-controller has observed the change, then its inventory's workload on the digest"
else fail "HelmRelease: $(tail -3 "$t/c/log")"; fi

new_case
frame 1 ks.json "$(ks $R $R True ReconciliationSucceeded 2 2 $hrid)"
frame 1 hr.json "$(hr True UpgradeSucceeded '{"status": {"inventory": null}}')"; frame 1 wl.json "$(deploy web $D 1 1)"
if run REVISION=$R DIGEST=$D HELM_RELEASE=apps/web && grep -q -- '-l helm.toolkit.fluxcd.io/name=web,helm.toolkit.fluxcd.io/namespace=apps' "$t/c/calls"; then
  pass "HelmRelease without an inventory (older Flux): its workloads by helm-controller's labels"
else fail "HelmRelease labels: $(tail -3 "$t/c/log")"; fi

new_case
frame 1 ks.json "$(ks $R $R True ReconciliationSucceeded 2 2)"
frame 1 hr.json "$(hr True UpgradeSucceeded '{"status": {"history": [{"version": 1, "chartVersion": "1.0.0+'"${OLD:0:12}"'"}]}}')"; frame 1 wl.json "$(deploy web $D 1 1)"
frame 2 hr.json "$(hr True UpgradeSucceeded '{"status": {"history": [{"version": 2, "chartVersion": "1.0.0+'"${R:0:12}"'"}]}}')"
if run REVISION=$R HELM_RELEASE=apps/web && [[ $(polls) == 2 ]]; then pass "a chart built from each commit counts once its version carries this commit"
else fail "chart version: $(tail -3 "$t/c/log")"; fi

new_case
frame 1 ks.json "$(ks $R $R True ReconciliationSucceeded 2 2)"
frame 1 hr.json "$(hr True UpgradeSucceeded '{"status": {"history": [{"version": 2, "chartVersion": "1.0.0+'"${OLD:0:12}"'"}, {"version": 3, "chartVersion": "1.0.0+'"${R:0:12}"'"}]}}')"
frame 1 wl.json "$(deploy web $D 1 1)"
if run REVISION=$R HELM_RELEASE=apps/web && [[ $(polls) == 1 ]]; then pass "the newest release is the highest version in the history, whatever its order"
else fail "history order: $(tail -3 "$t/c/log")"; fi

new_case
frame 1 ks.json "$(ks $R $R True ReconciliationSucceeded 2 2)"; frame 1 hr.json "$(hr True UpgradeSucceeded)"; frame 1 wl.json "$(deploy web $OTHER 1 1)"
frame 2 hr.json "$(hr False UpgradeFailed '{"stalled": true, "status": {"lastAttemptedRevision": "1.0.1"}}')"
if run REVISION=$R DIGEST=$D HELM_RELEASE=apps/web || ! said 'HelmRelease apps/web stalled' || [[ $(polls) != 2 ]]; then fail "a stalled HelmRelease must fail: $(tail -2 "$t/c/log"), polls $(polls)"
else pass "a HelmRelease that stalls on this deploy (retries exhausted) fails at once"; fi

new_case
frame 1 ks.json "$(ks $R $R True ReconciliationSucceeded 2 2)"; frame 1 hr.json "$(hr True UpgradeSucceeded)"; frame 1 wl.json "$(deploy web $OTHER 1 1)"
frame 2 hr.json "$(hr False RollbackSucceeded '{"metadata": {"generation": 6}, "status": {"observedGeneration": 6, "lastAttemptedGeneration": 6}}')"
if run REVISION=$R DIGEST=$D HELM_RELEASE=apps/web || ! said 'HelmRelease apps/web RollbackSucceeded' || [[ $(polls) != 2 ]]; then fail "a rolled-back HelmRelease must fail: $(tail -2 "$t/c/log"), polls $(polls)"
else pass "a HelmRelease that rolls back on this deploy fails at once"; fi

new_case
frame 1 ks.json "$(ks $R $R True ReconciliationSucceeded 2 2)"; frame 1 wl.json "$(deploy web $D 1 1)"
frame 1 hr.json "$(hr False RollbackSucceeded '{"stalled": true}')"
frame 3 hr.json "$(hr True UpgradeSucceeded '{"status": {"lastAttemptedRevision": "1.0.1"}}')"
if run REVISION=$R DIGEST=$D HELM_RELEASE=apps/web && [[ $(polls) == 3 ]]; then pass "a rollback an earlier deploy left doesn't fail this one: it waits for helm-controller's next attempt"
else fail "earlier rollback: $(tail -3 "$t/c/log"), polls $(polls)"; fi

new_case
frame 1 ks.json "$(ks $R $R True ReconciliationSucceeded 2 2)"; frame 1 hr.json "$(hr False UpgradeFailed)"; frame 1 wl.json "$(deploy web $D 1 1)"
frame 2 hr.json "$(hr True UpgradeSucceeded)"
if run REVISION=$R DIGEST=$D HELM_RELEASE=apps/web && [[ $(polls) == 2 ]]; then pass "a failed upgrade that Flux will retry waits for the retry"
else fail "upgrade retry: $(tail -3 "$t/c/log")"; fi

new_case
frame 1 ks.json "$(ks $R $R True ReconciliationSucceeded 2 2 $hrid)"; frame 1 wl.json "$(deploy web $D 1 1)"
frame 1 hr.json "$(hr True UpgradeSucceeded '{"metadata": {"generation": 6}}')"
frame 2 hr.json "$(hr True UpgradeSucceeded '{"metadata": {"generation": 6}, "status": {"observedGeneration": 6}}')"
if run REVISION=$R DIGEST=$D && [[ $(polls) == 2 ]] && grep -q 'get helmreleases.helm.toolkit.fluxcd.io web -n apps' "$t/c/calls"; then
  pass "a HelmRelease in the Kustomization's inventory is followed without helm-release"
else fail "HelmRelease from the inventory: $(tail -3 "$t/c/log")"; fi

# --- Kustomizations that apply Kustomizations
new_case
frame 1 ks.json "$(ks $R $R True ReconciliationSucceeded 2 2 $kid)"; frame 1 wl.json "$(deploy app $D 1 1)"
frame 1 ks-flux-system-child.json "$(kust child $OLD $OLD True ReconciliationSucceeded 2 2 $dep)"
frame 2 ks-flux-system-child.json "$(kust child $R $R True ReconciliationSucceeded 2 2 $dep)"
if run REVISION=$R && [[ $(polls) == 2 ]]; then pass "a Kustomization it applies must apply the same commit too (without a digest as well)"
else fail "child Kustomization: $(tail -3 "$t/c/log"), polls $(polls)"; fi

new_case
frame 1 ks.json "$(ks $R $R True ReconciliationSucceeded 2 2 $kid)"; frame 1 wl.json "$(deploy app $OTHER 1 1)"
frame 1 ks-flux-system-child.json "$(kust child $OLD $R False BuildFailed 2 2 $dep)"
if run REVISION=$R DIGEST=$D || ! said 'Kustomization flux-system/child BuildFailed' || [[ $(polls) != 1 ]]; then fail "a child failing on this commit must fail at once: $(tail -2 "$t/c/log")"
else pass "a Kustomization it applies failing on this commit fails at once, naming it"; fi

new_case
frame 1 ks.json "$(ks $R $R True ReconciliationSucceeded 2 2 $kid)"; frame 1 wl.json "$(deploy app $D 1 1)"
SRC=other; frame 1 ks-flux-system-child.json "$(kust child $NEW $NEW True ReconciliationSucceeded 2 2 $dep)"; SRC=manifests
if run REVISION=$R DIGEST=$D && [[ $(polls) == 1 ]]; then pass "a Kustomization it applies from another source only has to be Ready"
else fail "child from another source: $(tail -3 "$t/c/log")"; fi

new_case
frame 1 ks.json "$(ks $R $R True ReconciliationSucceeded 2 2 $kid)"; frame 1 wl.json "$(deploy web $OTHER 1 1)"
frame 1 ks-flux-system-child.json "$(kust child $R $R True ReconciliationSucceeded 2 2 $hrid)"; frame 1 hr.json "$(hr True UpgradeSucceeded)"
frame 2 wl.json "$(deploy web $D 1 1)"
if run REVISION=$R DIGEST=$D && [[ $(polls) == 2 ]] && said 'kustomizations=1/1 helmreleases=1/1'; then
  pass "three levels: Kustomization, the Kustomization it applies, its HelmRelease, and that one's Deployment"
else fail "three levels: $(tail -3 "$t/c/log")"; fi

# --- size
new_case
ids=() wls=() pad=$(printf 'x%.0s' $(seq 1 1500))
for i in $(seq 1 150); do
  ids+=("apps_app$i""_apps_Deployment")
  wls+=("$(deploy "app$i" $D 1 1 | jq -c --arg p "$pad" '.metadata.annotations = {pad: $p}')")
done
frame 1 ks.json "$(ks $R $R True ReconciliationSucceeded 2 2 "${ids[@]}")"; frame 1 wl.json "${wls[@]}"
if run REVISION=$R DIGEST=$D && said 'workloads=150/150'; then pass "150 workloads (over 128 KiB of JSON, one argument's limit on Linux)"
else fail "large inventory: $(tail -2 "$t/c/log" | cut -c1-300)"; fi

# --- kubectl errors
new_case
frame 1 ks.json "$(ks $R $R True ReconciliationSucceeded 2 2 $dep)"; frame 1 wl.json "$(deploy app $D 1 1)"
printf '%s\n' 'Error from server (Forbidden): kustomizations.kustomize.toolkit.fluxcd.io "app" is forbidden: User "ci" cannot get resource' >"$t/c/frames/1/error"
if run REVISION=$R DIGEST=$D || ! said 'forbidden' || [[ $(wc -l <"$t/c/calls" | tr -d ' ') != 1 ]]; then fail "forbidden must fail at once: $(tail -2 "$t/c/log")"
else pass "forbidden fails at once, saying what the identity needs"; fi

new_case
frame 1 ks.json "$(ks $R $R True ReconciliationSucceeded 2 2 $dep)"
printf '%s\n' 'Error from server (NotFound): kustomizations.kustomize.toolkit.fluxcd.io "app" not found' >"$t/c/frames/1/error"
if run REVISION=$R DIGEST=$D || ! said 'not found'; then fail "not found must fail at once: $(tail -2 "$t/c/log")"; else pass "a Kustomization that doesn't exist fails at once"; fi

new_case
printf '%s\n' 'error: the server doesn'"'"'t have a resource type "kustomizations"' >"$t/c/frames/1/error" 2>/dev/null || { mkdir -p "$t/c/frames/1"; printf '%s\n' "error: the server doesn't have a resource type \"kustomizations\"" >"$t/c/frames/1/error"; }
if run REVISION=$R DIGEST=$D || ! said "Flux isn't installed"; then fail "no Flux must fail at once: $(tail -2 "$t/c/log")"; else pass "a cluster without Flux fails at once"; fi

new_case
frame 1 ks.json "$(ks $R $R True ReconciliationSucceeded 2 2 $dep)"; frame 1 wl.json "$(deploy app $D 1 1)"
printf '%s\n' 'Unable to connect to the server: dial tcp 10.0.0.1:443: i/o timeout' >"$t/c/frames/1/error"
mkdir -p "$t/c/frames/2"
if run REVISION=$R DIGEST=$D && said 'API error: Unable to connect' && [[ $(polls) == 2 ]]; then pass "a connection error is retried"
else fail "transient error: $(tail -3 "$t/c/log")"; fi

# --- reconcile
new_case
frame 1 ks.json "$(ks $R $R True ReconciliationSucceeded 2 2 $dep)"; frame 1 wl.json "$(deploy app $D 1 1)"; frame 1 hr.json "$(hr True UpgradeSucceeded)"
if run REVISION=$R DIGEST=$D HELM_RELEASE=apps/web RECONCILE=true \
  && grep -q '^--request-timeout=20s annotate --overwrite gitrepositories.source.toolkit.fluxcd.io manifests -n flux-system reconcile.fluxcd.io/requestedAt=' "$t/c/calls" \
  && grep -q 'annotate --overwrite kustomizations.kustomize.toolkit.fluxcd.io app -n flux-system' "$t/c/calls" \
  && grep -q 'annotate --overwrite helmreleases.helm.toolkit.fluxcd.io web -n apps' "$t/c/calls"; then
  pass "reconcile asks Flux to fetch the source and reconcile the Kustomization and HelmRelease now"
else fail "reconcile: $(cat "$t/c/log" | tr "\n" "|"); calls: $(grep annotate "$t/c/calls" | tr "\n" "|")"; fi

new_case
frame 1 ks.json "$(ks $R $R True ReconciliationSucceeded 2 2 $dep)"; touch "$t/c/forbid-annotate"
if run REVISION=$R DIGEST=$D RECONCILE=true || ! said 'reconcile needs get and patch'; then fail "reconcile without patch must fail: $(tail -2 "$t/c/log")"
else pass "reconcile without patch rights fails, saying so"; fi

# --- inputs
new_case
bad=0
for c in "DIGEST= REVISION=|set digest or revision" "DIGEST=sha256:abc|digest must be" "REVISION=main|revision must be" \
  "KUSTOMIZATION=a/b/c|kustomization must be" "KUSTOMIZATION=Flux_System/app|kustomization must be" "HELM_RELEASE=a/b/c|helm-release must be" \
  "RECONCILE=yes|reconcile must be" "TIMEOUT=5m|timeout must be"; do
  vars=${c%%|*} want=${c#*|}
  # shellcheck disable=SC2086  # VAR=VALUE words
  if run REVISION=$R DIGEST=$D $vars || ! said "$want" || [[ -s $t/c/calls ]]; then bad=1; echo "  $vars: $(tail -1 "$t/c/log")"; fi
  : >"$t/c/calls"
done
if [[ $bad == 0 ]]; then pass "bad inputs are refused before any call to the cluster"; else fail "bad inputs"; fi

echo "$n checks, $fails failed"
[[ $fails == 0 ]] && echo "all flux-wait checks passed"
[[ $fails == 0 ]]
