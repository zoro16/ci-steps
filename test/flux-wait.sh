#!/usr/bin/env bash
# deploy/flux-wait against a fake kubectl that replays frames of Flux and workload JSON, one frame per poll: when this
# deploy counts as applied, when it fails early or waits, the HelmRelease paths, kubectl errors, reconcile, and inputs.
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

# The fake kubectl. Each get of the Kustomization starts the next poll (frames/<poll>/); files a frame leaves out
# come from the latest earlier frame. frames/<poll>/error is its stderr for that poll's first call (then exit 1).
mkdir -p "$t/bin"
cat >"$t/bin/kubectl" <<'EOF'
#!/usr/bin/env bash
set -eu
d=$FAKE_DIR
echo "$*" >>"$d/calls"
[ "$(wc -l <"$d/calls")" -le 100 ] || { echo "error: You must be logged in to the server (Unauthorized)" >&2; exit 1; }
ns='' sel='' pos=()
while [ $# -gt 0 ]; do
  case $1 in
    --request-timeout=* | --ignore-not-found | --overwrite) ;;
    -n) ns=$2; shift ;;
    -l) sel=$2; shift ;;
    -o) shift ;;
    *) pos+=("$1") ;;
  esac
  shift
done
poll=$(cat "$d/poll" 2>/dev/null || echo 0)
frame() { local p=$poll; while [ "$p" -ge 1 ]; do [ -f "$d/frames/$p/$1" ] && { cat "$d/frames/$p/$1"; return; }; p=$((p - 1)); done; echo null; }
case ${pos[0]} in
  annotate)
    [ ! -f "$d/forbid-annotate" ] || { echo "Error from server (Forbidden): ${pos[1]} \"${pos[2]}\" is forbidden: cannot patch" >&2; exit 1; }
    exit 0 ;;
  get) ;;
  *) echo "fake kubectl: no ${pos[0]}" >&2; exit 2 ;;
esac
if [ "${pos[1]}" = kustomizations.kustomize.toolkit.fluxcd.io ]; then
  poll=$((poll + 1)); echo "$poll" >"$d/poll"
  if [ -f "$d/frames/$poll/error" ] && [ ! -f "$d/frames/$poll/error.done" ]; then
    touch "$d/frames/$poll/error.done"; cat "$d/frames/$poll/error" >&2; exit 1
  fi
  frame ks.json; exit 0
fi
[ "${pos[1]}" != helmreleases.helm.toolkit.fluxcd.io ] || { frame hr.json; exit 0; }
if [ -n "$sel" ]; then  # deployments,statefulsets,daemonsets -l k=v,k=v
  frame wl.json | jq --arg ns "$ns" --arg sel "$sel" '{kind: "List", items: [.[]? | select(.metadata.namespace == $ns)
    | select(. as $w | all($sel | split(",")[] | split("="); $w.metadata.labels[.[0]] == .[1]))]}'
  exit 0
fi
want=$(printf '%s\n' "${pos[@]:1}" | jq -R . | jq -sc .)
frame wl.json | jq --arg ns "$ns" --argjson want "$want" '[.[]? | . as $w | select($w.metadata.namespace == $ns
  and ($want | index("\($w.kind | ascii_downcase)/\($w.metadata.name)")))] as $f
  | if ($want | length) == 1 then ($f[0] // empty) else {kind: "List", items: $f} end'
EOF
printf '#!/bin/sh\nexit 0\n' >"$t/bin/sleep"
chmod +x "$t/bin/kubectl" "$t/bin/sleep"

# ks APPLIED ATTEMPTED READY REASON [GEN OBSERVED] [INVENTORY-ID...]: a Kustomization (revisions as Flux writes them).
ks() {
  local ids; ids=$(printf '%s\n' "${@:7}" | jq -R 'select(. != "") | {id: ., v: "v1"}' | jq -sc .)
  jq -nc --arg a "$1" --arg at "$2" --arg s "$3" --arg r "$4" --argjson g "${5:-2}" --argjson o "${6:-2}" --argjson ids "$ids" '
    {metadata: {name: "app", namespace: "flux-system", generation: $g},
     spec: {sourceRef: {kind: "GitRepository", name: "manifests"}},
     status: {observedGeneration: $o, lastAppliedRevision: (if $a == "" then null else "main@sha1:\($a)" end),
              lastAttemptedRevision: "main@sha1:\($at)", inventory: {entries: $ids},
              conditions: [{type: "Ready", status: $s, reason: $r, message: "\($r) message"}]}}'
}
# deploy NAME IMAGE UPDATED AVAILABLE [REPLICAS-NOW] [STUCK]: a one-replica Deployment in namespace apps.
deploy() {
  jq -nc --arg n "$1" --arg i "$2" --argjson u "$3" --argjson a "$4" --argjson r "${5:-1}" --arg stuck "${6:-}" '
    {kind: "Deployment", metadata: {name: $n, namespace: "apps", generation: 3, labels: {"helm.toolkit.fluxcd.io/name": "web", "helm.toolkit.fluxcd.io/namespace": "apps"}},
     spec: {replicas: 1, template: {spec: {containers: [{name: "c", image: "registry/app@\($i)"}]}}},
     status: {observedGeneration: 3, updatedReplicas: $u, availableReplicas: $a, replicas: $r,
              conditions: (if $stuck == "" then [] else [{type: "Progressing", status: "False", reason: "ProgressDeadlineExceeded"}] end)}}'
}
# hr READY REASON [GEN OBSERVED] [CHART-VERSION] [LAST-DEPLOYED] [STALLED] [INVENTORY]: a HelmRelease apps/web.
hr() {
  jq -nc --arg s "$1" --arg r "$2" --argjson g "${3:-5}" --argjson o "${4:-5}" --arg cv "${5:-1.0.0}" --arg ld "${6:-2000-01-01T00:00:00Z}" \
    --arg st "${7:-}" --arg inv "${8:-apps_web_apps_Deployment}" '
    {metadata: {name: "web", namespace: "apps", generation: $g},
     spec: {},
     status: ({observedGeneration: $o, history: [{chartVersion: $cv, lastDeployed: $ld}],
              conditions: ([{type: "Ready", status: $s, reason: $r, message: "\($r) message"}]
                + (if $st == "" then [] else [{type: "Stalled", status: "True", reason: "RetriesExceeded", message: "upgrade retries exhausted"}] end))}
              + (if $inv == "-" then {} else {inventory: {entries: [{id: $inv, v: "v1"}]}} end))}'
}
# frame POLL FILE JSON...: what the fake kubectl serves from that poll on (wl.json takes several objects: an array).
frame() { local p=$1 f=$2; shift 2; mkdir -p "$t/c/frames/$p"; if [[ $f == wl.json ]]; then printf '%s\n' "$@" | jq -sc . >"$t/c/frames/$p/$f"; else printf '%s\n' "$1" >"$t/c/frames/$p/$f"; fi; }
new_case() { rm -rf "$t/c" && mkdir -p "$t/c/frames" "$t/c/rt" && : >"$t/c/calls" && : >"$t/c/out"; }
# run VAR=VALUE...: deploy/flux-wait with those inputs; output in $t/c/log, outputs in $t/c/out.
run() {
  env -i PATH="$t/bin:/usr/bin:/bin" HOME="$t" RUNNER_TEMP="$t/c/rt" GITHUB_OUTPUT="$t/c/out" GITHUB_STEP_SUMMARY=/dev/null \
    CI_STEPS_NO_JQ_FETCH=1 FAKE_DIR="$t/c" KUSTOMIZATION=flux-system/app TIMEOUT=60 "$@" "$BASH" "$root/deploy/flux-wait/wait.sh" >"$t/c/log" 2>&1
}
out() { sed -n "s/^$1=//p" "$t/c/out"; }
said() { grep -q -- "$1" "$t/c/log"; }
polls() { cat "$t/c/poll" 2>/dev/null || echo 0; }
dep=apps_app_apps_Deployment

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
frame 1 ks.json "$(ks $R $R True ReconciliationSucceeded 2 2 apps_web_helm.toolkit.fluxcd.io_HelmRelease)"
# The digest already runs (an earlier deploy): only helm-controller observing the new generation can end the wait.
frame 1 hr.json "$(hr True UpgradeSucceeded 6 5)"; frame 1 wl.json "$(deploy web $D 1 1)"
frame 2 hr.json "$(hr True UpgradeSucceeded 6 6)"
if run REVISION=$R DIGEST=$D HELM_RELEASE=apps/web && [[ $(polls) == 2 ]]; then pass "HelmRelease: waits until helm-controller has observed the change, then its inventory's workload on the digest"
else fail "HelmRelease: $(tail -3 "$t/c/log")"; fi

new_case
frame 1 ks.json "$(ks $R $R True ReconciliationSucceeded 2 2 apps_web_helm.toolkit.fluxcd.io_HelmRelease)"
frame 1 hr.json "$(hr True UpgradeSucceeded 5 5 1.0.0 2000-01-01T00:00:00Z '' -)"; frame 1 wl.json "$(deploy web $D 1 1)"
if run REVISION=$R DIGEST=$D HELM_RELEASE=apps/web && grep -q -- '-l helm.toolkit.fluxcd.io/name=web,helm.toolkit.fluxcd.io/namespace=apps' "$t/c/calls"; then
  pass "HelmRelease without an inventory (older Flux): its workloads by helm-controller's labels"
else fail "HelmRelease labels: $(tail -3 "$t/c/log")"; fi

new_case
frame 1 ks.json "$(ks $R $R True ReconciliationSucceeded 2 2)"
frame 1 hr.json "$(hr True UpgradeSucceeded 5 5 "1.0.0+${OLD:0:12}")"; frame 1 wl.json "$(deploy web $D 1 1)"
frame 2 hr.json "$(hr True UpgradeSucceeded 5 5 "1.0.0+${R:0:12}")"
if run REVISION=$R HELM_RELEASE=apps/web && [[ $(polls) == 2 ]]; then pass "a chart built from each commit counts once its version carries this commit"
else fail "chart version: $(tail -3 "$t/c/log")"; fi

new_case
frame 1 ks.json "$(ks $R $R True ReconciliationSucceeded 2 2)"; frame 1 hr.json "$(hr False UpgradeFailed 5 5 1.0.0 x stalled)"
if run REVISION=$R DIGEST=$D HELM_RELEASE=apps/web || ! said 'HelmRelease stalled'; then fail "a stalled HelmRelease must fail: $(tail -2 "$t/c/log")"
else pass "a HelmRelease that has stalled (retries exhausted) fails at once"; fi

new_case
frame 1 ks.json "$(ks $R $R True ReconciliationSucceeded 2 2)"; frame 1 hr.json "$(hr False RollbackSucceeded 5 5)"
if run REVISION=$R DIGEST=$D HELM_RELEASE=apps/web || ! said 'RollbackSucceeded'; then fail "a rolled-back HelmRelease must fail: $(tail -2 "$t/c/log")"
else pass "a HelmRelease that rolled back fails at once"; fi

new_case
frame 1 ks.json "$(ks $R $R True ReconciliationSucceeded 2 2)"; frame 1 hr.json "$(hr False UpgradeFailed 5 5)"; frame 1 wl.json "$(deploy web $D 1 1)"
frame 2 hr.json "$(hr True UpgradeSucceeded 5 5)"
if run REVISION=$R DIGEST=$D HELM_RELEASE=apps/web && [[ $(polls) == 2 ]]; then pass "a failed upgrade that Flux will retry waits for the retry"
else fail "upgrade retry: $(tail -3 "$t/c/log")"; fi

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
if run REVISION=$R DIGEST=$D RECONCILE=true || ! said 'reconcile needs patch'; then fail "reconcile without patch must fail: $(tail -2 "$t/c/log")"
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
