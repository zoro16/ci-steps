#!/usr/bin/env bash
# What must not count as success, against fakes: a deploy that Argo CD or a VM hasn't made, a container that keeps
# crashing, an image the compose file doesn't use, vulnerabilities Yarn 1 reports in its exit code, a cost Infracost
# could not work out, and a message about jobs that didn't run.
# shellcheck disable=SC2016 # the fakes' own variables
set -euo pipefail
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
work=$(mktemp -d); work=$(cd "$work" && pwd -P)
trap 'rm -rf "$work"' EXIT
fails=0
pass() { echo "ok: $*"; }
fail() { echo "FAIL: $*"; fails=$((fails + 1)); }
mkdir "$work/bin" "$work/rt"
export RUNNER_TEMP=$work/rt CALLS=$work/calls
printf '#!/bin/sh\n' >"$work/bin/sleep"; chmod +x "$work/bin/sleep"  # polls without waiting
# refused NAME TEXT CMD...: CMD fails and says TEXT.
refused() {
  local name=$1 text=$2; shift 2
  if "$@"; then fail "$name: passed: $(tail -2 "$work/log")"; elif grep -qF -- "$text" "$work/log"; then pass "$name"; else fail "$name: $(tail -3 "$work/log")"; fi
}

# --- deploy/argocd-wait. The fake Argo CD answers poll N with frames/N.json, and after the last one with a 401.
cat >"$work/bin/curl" <<'FAKE'
#!/usr/bin/env bash
while [ $# -gt 0 ]; do [ "$1" != -o ] || out=$2; shift; done
cat >/dev/null
n=$(($(cat "$FRAMES/n" 2>/dev/null || echo 0) + 1)); echo "$n" >"$FRAMES/n"
if [ -f "$FRAMES/$n.json" ]; then cat "$FRAMES/$n.json" >"$out"; printf 200; else echo "no more frames" >"$out"; printf 401; fi
FAKE
chmod +x "$work/bin/curl"
D=sha256:$(printf '%064d' 1) OLD=$(printf '%040d' 0) R=$(printf '%040d' 1) NEW=$(printf '%040d' 2)
# app SYNC HEALTH COMPARED DEPLOYED SYNCED FINISHED [PHASE]: an application compared with commit COMPARED, whose last
# successful sync was DEPLOYED and whose last operation synced SYNCED. It has run the image before (an old ReplicaSet).
app() {
  jq -n --arg sync "$1" --arg health "$2" --arg rev "$3" --arg dep "$4" --arg op "$5" --arg at "$6" --arg phase "${7:-Succeeded}" --arg d "$D" \
    '{status: {sync: {status: $sync, revision: $rev}, health: {status: $health}, history: [{revision: $dep}],
      operationState: {phase: $phase, finishedAt: $at, syncResult: {revision: $op}}, summary: {images: ["ghcr.io/acme/api@\($d)", "ghcr.io/acme/api:1"]}}}'
}
# argocd REVISION FRAME...
argocd() {
  local rev=$1 i=0 f; shift
  rm -rf "$work/frames"; mkdir "$work/frames"
  for f in "$@"; do i=$((i + 1)); echo "$f" >"$work/frames/$i.json"; done
  env PATH="$work/bin:$PATH" FRAMES="$work/frames" SERVER=https://argocd.example.test TOKEN=t APP=web DIGEST="${DIGEST-$D}" REVISION="$rev" TIMEOUT=60 APP_NAMESPACE='' \
    GITHUB_OUTPUT="$work/out" GITHUB_STEP_SUMMARY=/dev/null "$root/deploy/argocd-wait/wait.sh" >"$work/log" 2>&1
}
past=2020-01-01T00:00:00Z later=2099-01-01T00:00:00Z
before=$(app Synced Healthy "$OLD" "$OLD" "$OLD" $past)
if argocd "$R" "$before" "$(app OutOfSync Healthy "$R" "$OLD" "$OLD" $past)" "$(app Synced Healthy "$R" "$R" "$R" $later)" && grep -qx "revision=$R" "$work/out"; then
  pass "argocd-wait: this commit, synced and healthy"; else fail "argocd: $(tail -3 "$work/log")"; fi
refused "argocd-wait: a new sync of the commit that was there (self-heal) isn't this deploy" 'no more frames' argocd "$R" "$before" "$(app Synced Healthy "$OLD" "$OLD" "$OLD" $later)"
if argocd "$R" "$before" "$(app OutOfSync Healthy "$NEW" "$OLD" "$NEW" $past Running)" "$(app Synced Healthy "$NEW" "$NEW" "$NEW" $later)"; then
  pass "argocd-wait: a newer commit, synced in its place"; else fail "argocd newer: $(tail -3 "$work/log")"; fi
if argocd '' "$(app OutOfSync Healthy "$R" "$OLD" "$R" $past Running)" "$(app Synced Healthy "$R" "$R" "$R" $later)"; then
  pass "argocd-wait: no revision given, a sync that was running when it began"; else fail "argocd digest only: $(tail -3 "$work/log")"; fi
# Without a commit (argocd app set, Image Updater): only the image changes. And a sync that ended before the first answer.
if argocd '' "$before" "$(app Synced Healthy "$OLD" "$OLD" "$OLD" $later)"; then pass "argocd-wait: no revision given, the same commit with another image"; else fail "argocd, no commit: $(tail -3 "$work/log")"; fi
if argocd '' "$(app Synced Healthy "$R" "$R" "$R" $later)" && argocd "$R" "$(app Synced Healthy "$NEW" "$NEW" "$NEW" $later)"; then
  pass "argocd-wait: a sync that ended before the first answer"; else fail "argocd, quick sync: $(tail -3 "$work/log")"; fi
DIGEST='' refused "argocd-wait: another commit, and no digest to show that ours is in it" 'no more frames' argocd "$R" "$before" "$(app Synced Healthy "$NEW" "$NEW" "$NEW" $later)"
if DIGEST='' argocd "$R" "$before" "$(app Synced Healthy "$R" "$R" "$R" $later)"; then pass "argocd-wait: this commit, without a digest"; else fail "argocd, revision only: $(tail -3 "$work/log")"; fi
several() { jq --arg x "$OLD" '.status |= (.sync |= (.revisions = [$x, .revision] | del(.revision)) | .history |= map(.revisions = [$x, .revision] | del(.revision))
  | .operationState.syncResult |= (.revisions = [$x, .revision] | del(.revision)))' <<<"$1"; }
if argocd "$R" "$(several "$before")" "$(several "$(app Synced Healthy "$R" "$R" "$R" $later)")" && grep -qx "revision=$OLD,$R" "$work/out"; then
  pass "argocd-wait: an application with several sources"; else fail "argocd sources: $(tail -3 "$work/log")"; fi
refused "argocd-wait: and its old state again" 'no more frames' argocd "$R" "$(several "$before")" "$(several "$(app Synced Healthy "$OLD" "$OLD" "$OLD" $later)")"
refused "argocd-wait: a failed sync of this commit" 'sync-Failed' argocd "$R" "$before" "$(app OutOfSync Healthy "$R" "$OLD" "$R" $later Failed)"

# --- the agent on a VM. Compose runs $RUNS; each look at the container is the next word of $STATES (state:restarts).
cat >"$work/bin/curl" <<'FAKE'
#!/bin/sh
echo '{"access_token": "t"}'
FAKE
cat >"$work/bin/docker" <<'FAKE'
#!/usr/bin/env bash
case "$*" in
  login*) cat >/dev/null ;;
  "compose ps"*) for ((i = 1; i <= ${CONTAINERS:-1}; i++)); do echo "c$i"; done
    [[ -z ${LEFT:-} || $3 != -*a* ]] || echo left ;;  # a container of docker compose run, listed with -a only
  *compose.oneoff*) [[ "$*" == *left ]] && echo True || echo False ;;
  *Config.Image*) [[ "$*" == *left ]] && echo old || echo "$RUNS" ;;
  inspect*) echo x >>"$CALLS"; i=$(wc -l <"$CALLS"); read -ra s <<<"$STATES"; ((i <= ${#s[@]})) || i=${#s[@]}
    echo "${s[i - 1]%:*} ${s[i - 1]#*:} 2026-01-01T00:00:0${s[i - 1]#*:}Z" ;;
  logs*) echo "a log line" ;;
esac
FAKE
SED=$(command -v sed); export SED
cat >"$work/bin/sed" <<'FAKE'
#!/bin/sh
# The agent runs on Linux; macOS's own sed has another -i.
[ "$1" = -i ] || exec "$SED" "$@"
"$SED" "$2" "$3" >"$3.new" && cat "$3.new" >"$3" && rm "$3.new"
FAKE
chmod +x "$work/bin/"*; mkdir "$work/compose"; image=europe-docker.pkg.dev/acme/apps/web@$D
agent() { # STATES [VAR=value...]
  : >"$CALLS"; local s=$1; shift
  env PATH="$work/bin:$PATH" CI_STEPS_AGENT_CONFIG=/nonexistent COMPOSE_DIR="$work/compose" SERVICES=web ALLOWED_IMAGES=europe-docker.pkg.dev/acme/apps/ HEALTH_TIMEOUT=40 \
    STATES="$s" RUNS="$image" "$@" "$BASH" "$root/deploy/gce/agent/ci-steps-agent" run web "$image" >"$work/log" 2>&1
}
looks() { wc -l <"$CALLS" | tr -d ' '; }
if agent 'starting:0 starting:0 healthy:0' && [[ $(looks) == 3 ]]; then pass "ci-steps-agent: healthy"; else fail "agent: $(looks) looks, $(cat "$work/log")"; fi
if agent 'created:0 running:0' && [[ $(looks) == 7 ]]; then pass "ci-steps-agent: no healthcheck, and still running ten seconds later"; else fail "agent running: $(looks) looks, $(cat "$work/log")"; fi
refused "ci-steps-agent: a container that crashes and is restarted" 'not healthy after 40s' agent "$(for i in $(seq 1 30); do printf 'running:%s running:%s restarting:%s ' "$i" "$i" "$i"; done)"
refused "ci-steps-agent: a container that stops" 'container is exited' agent 'running:0 running:0 exited:0'
refused "ci-steps-agent: a compose file with another image" 'image: ${IMAGE_WEB}' agent healthy:0 RUNS=docker.io/library/nginx:1
refused "ci-steps-agent: no container" 'started no container' agent healthy:0 CONTAINERS=0
if agent healthy:0 LEFT=1; then pass "ci-steps-agent: a container that docker compose run left isn't the service"; else fail "agent, one-off: $(cat "$work/log")"; fi
refused "ci-steps-agent: and doesn't stand in for it" 'started no container' agent healthy:0 CONTAINERS=0 LEFT=1
refused "ci-steps-agent: one of two containers is unhealthy" 'container is unhealthy' agent 'healthy:0 unhealthy:0' CONTAINERS=2
if agent 'running:0' HEALTH_TIMEOUT=6; then pass "ci-steps-agent: a short HEALTH_TIMEOUT still works"; else fail "agent short: $(cat "$work/log")"; fi
rm "$work/bin/curl" "$work/bin/docker" "$work/bin/sed"

# --- deploy/gce: what it says when the deployer's permissions don't reach
cat >"$work/bin/gcloud" <<'FAKE'
#!/bin/sh
case "$*" in
  *add-metadata*) [ -z "$NO_SET" ] || { echo "ERROR: Required 'iam.serviceAccounts.actAs' permission" >&2; exit 1; } ;;
  *) echo "$SAYS" >&2; exit 1 ;;
esac
FAKE
chmod +x "$work/bin/gcloud"
gce() { env PATH="$work/bin:$PATH" PROJECT=p ZONE=z INSTANCES=vm-1 SERVICE=web IMAGE="$image" METHOD=agent TIMEOUT=0 NO_SET='' GITHUB_OUTPUT="$work/out" GITHUB_STEP_SUMMARY=/dev/null "$@" "$root/deploy/gce/deploy.sh" >"$work/log" 2>&1; }
refused "deploy/gce: no permission to set metadata" 'iam.serviceAccounts.actAs on the service account it runs as' gce NO_SET=1
refused "deploy/gce: no permission to read the report" "can't be read: needs compute.instances.getGuestAttributes" gce SAYS="ERROR: - Required 'compute.instances.getGuestAttributes' permission for 'projects/p/zones/z/instances/vm-1'"
refused "deploy/gce: no report: gcloud's last answer" "last answer: ERROR: guest attributes are disabled" gce SAYS="ERROR: guest attributes are disabled"
rm "$work/bin/gcloud"

# --- vuln-scan/node with Yarn 1: the exit code is the sum of the severities, whatever --level says
awk '/^      run: \|/ { on = 1; next } on { sub(/^        /, ""); print }' "$root/vuln-scan/node/action.yml" >"$work/step.sh"
mkdir "$work/app"; echo '{"name": "app"}' >"$work/app/package.json"; touch "$work/app/yarn.lock"
printf '#!/bin/sh\necho "yarn $*" >>"$CALLS"; [ -z "$SAYS" ] || echo "$SAYS"; exit "$RC"\n' >"$work/bin/yarn"; chmod +x "$work/bin/yarn"
yarn() { # LEVEL RC [SAYS]
  : >"$CALLS"
  (cd "$work/app" && env PATH="$work/bin:$PATH" GITHUB_ACTION_PATH="$root/vuln-scan/node" LEVEL="$1" PROD=false RC="$2" SAYS="${3-3 vulnerabilities found - Packages audited: 120}" \
    "$BASH" -e -o pipefail "$work/step.sh") >"$work/log" 2>&1
}
if yarn high 0 && yarn high 7 && yarn critical 15 && yarn low 1; then pass "vuln-scan/node, Yarn 1: only findings below fail-on"; else fail "yarn: $(cat "$work/log")"; fi
refused "vuln-scan/node, Yarn 1: a high one at high" 'vulnerabilities at or above high' yarn high 8
refused "vuln-scan/node, Yarn 1: a critical one at low" 'vulnerabilities at or above low' yarn low 16
refused "vuln-scan/node, Yarn 1: an audit that did not finish" 'yarn audit did not finish (exit 1)' yarn high 1 'error Error: https://registry.yarnpkg.com/-/npm/v1/security/audits: ENOTFOUND'
touch "$work/app/.yarnrc.yml"
if yarn high 0 && grep -qx 'yarn npm audit --all --recursive --severity high' "$CALLS"; then pass "vuln-scan/node, Yarn 2+: every workspace"; else fail "berry: $(cat "$CALLS")"; fi

# --- notify/webhook: the outcome of a run
cat >"$work/bin/curl" <<'FAKE'
#!/bin/sh
while [ $# -gt 0 ]; do [ "$1" != --data-binary ] || printf '%s\n' "$2" >"$CALLS"; shift; done; cat >/dev/null
FAKE
chmod +x "$work/bin/curl"
notify() { # JOBS [STATUS]
  : >"$CALLS"
  env PATH="$work/bin:$PATH" WEBHOOKS=https://hooks.example.test/x JOBS="$1" STATUS="${2:-}" TITLE=t DETAILS='' URL=https://example.test/run GITHUB_OUTPUT=/dev/null \
    "$root/notify/webhook/notify.sh" >"$work/log" 2>&1
}
told() { jq -r '"\(.status)|\(.details)"' "$CALLS"; }
says() { if notify "$2" "${4:-}" && [[ $(told) == "$3" ]]; then pass "notify/webhook: $1"; else fail "notify, $1: $(cat "$work/log"; told)"; fi; }
says "all passed" '{"a": {"result": "success"}}' 'success|'
says "skipped jobs are named" '{"a": {"result": "success"}, "b": {"result": "skipped"}, "c": {"result": "skipped"}}' 'success|skipped: b, c'
says "nothing ran" '{"a": {"result": "skipped"}}' 'skipped|skipped: a'
says "a failure comes first" '{"a": {"result": "cancelled"}, "b": {"result": "failure"}, "c": {"result": "skipped"}}' $'failure|a: cancelled\nb: failure\nskipped: c'
says "a status given" '{}' 'success|' success
refused "notify/webhook: neither status nor jobs" 'set status, or jobs' notify '{}'

# --- cost/terraform: a project Infracost could not read. Its lib/common.sh is the real one with a fake download.
mkdir -p "$work/steps/cost/terraform" "$work/steps/lib"; cp "$root/cost/terraform/cost.sh" "$work/steps/cost/terraform/"
printf 'source "%s/lib/common.sh"\ntool_fetch() { TOOL_BIN=%s/bin/infracost; }\n' "$root" "$work" >"$work/steps/lib/common.sh"
cat >"$work/bin/infracost" <<'FAKE'
#!/bin/sh
c=$1; while [ $# -gt 0 ]; do [ "$1" != --out-file ] || out=$2; shift; done
case $c in breakdown) printf '%s' "$BASE_JSON" >"$out" ;; diff) printf '%s' "$DIFF_JSON" >"$out" ;; esac
FAKE
chmod +x "$work/bin/infracost"
git init -q -b main "$work/up" && git -C "$work/up" -c user.name=t -c user.email=t@example.test commit -q --allow-empty -m x && git clone -q "$work/up" "$work/infra"
cost() { # BASE DIFF
  (cd "$work/infra" && env INFRACOST_API_KEY=k PR=1 BASE_REF=main FAIL_ABOVE=100 VERSION='' CONFIG='' WORKDIR=. VAR_FILES='' GH_TOKEN=t COMMENT=false GITHUB_SERVER_URL=https://github.com \
    GITHUB_REPOSITORY=acme/infra GITHUB_OUTPUT="$work/out" GITHUB_STEP_SUMMARY=/dev/null BASE_JSON="$1" DIFF_JSON="$2" "$work/steps/cost/terraform/cost.sh") >"$work/log" 2>&1
}
fine='{"projects": [{"name": "web", "metadata": {}}], "totalMonthlyCost": "10", "diffTotalMonthlyCost": "1"}'
broken='{"projects": [{"name": "web", "metadata": {"errors": [{"code": 1, "message": "no value for\nvariable region"}]}}], "totalMonthlyCost": "0", "diffTotalMonthlyCost": "0"}'
if cost "$fine" "$fine" && ! grep -q '^::warning' "$work/log"; then pass "cost/terraform: every project priced"; else fail "cost: $(cat "$work/log")"; fi
refused "cost/terraform: a project that can't be read isn't free" 'could not price every project: web: no value for variable region' cost "$fine" "$broken"
past='{"projects": [{"name": "web", "metadata": {"pastErrors": [{"message": "x"}], "errors": [{"message": "Diff baseline error: x"}]}}], "totalMonthlyCost": "10", "diffTotalMonthlyCost": "0"}'
if cost "$broken" "$past"; then pass "cost/terraform: the base branch's error, which a diff lists too, doesn't fail the pull request"; else fail "cost, past error: $(cat "$work/log")"; fi
refused "cost/terraform: an error of both branches does" 'could not price every project: web: y' cost "$broken" "$(jq -c '.projects[0].metadata.currentErrors = [{message: "y"}]' <<<"$past")"
if cost "$broken" "$fine" && grep -q '^::warning::infracost could not price every project on main' "$work/log"; then pass "cost/terraform: on the base branch, a warning"; else fail "cost base: $(cat "$work/log")"; fi

if (( fails )); then echo "$fails check(s) failed"; exit 1; fi
echo "all outcome checks passed"
