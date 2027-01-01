#!/usr/bin/env bash
# Poll an Argo CD application until it is Synced and Healthy on the given digest (or commit), or fails. A failed sync
# fails early only when it was for this revision; an older failure, or one for a newer commit, waits for the timeout.
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/common.sh"
# shellcheck source=lib/auth.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/auth.sh"
set -euo pipefail
: "${SERVER:?}" "${TOKEN:?}" "${APP:?}"

[[ -n $DIGEST || -n $REVISION ]] || die "set digest or revision: without one there is nothing to wait for"
[[ -z $DIGEST || $DIGEST =~ ^sha256:[0-9a-f]{64}$ ]] || die "digest must be sha256:<64 hex digits>, not '$DIGEST'"
[[ $APP =~ ^[a-z0-9]([-a-z0-9.]*[a-z0-9])?$ ]] || die "not an application name: '$APP'"
[[ $TIMEOUT =~ ^[0-9]+$ ]] || die "timeout must be seconds, not '$TIMEOUT'"
auth_url "$SERVER" server  # https only: the token would travel in clear
mask "$TOKEN"

url="${SERVER%/}/api/v1/applications/$APP"
q=${APP_NAMESPACE:+appNamespace=$(jq -rn --arg n "$APP_NAMESPACE" '$n | @uri')}
started=$(date -u +%Y-%m-%dT%H:%M:%SZ)  # Argo CD's timestamps are RFC 3339 UTC, so they compare as strings
# A commit, or with several sources all of them.
key='def key: if (.revision // "") != "" then .revision else (.revisions // [] | join(",")) end;'
before='' first=true  # what was deployed when we began: a sync that finishes later but deploys that again isn't ours
deadline=$((SECONDS + TIMEOUT)) n=0 state='no answer yet' body=$(mktemp "${RUNNER_TEMP:?}/argocd.XXXXXX")
while :; do
  # Every 30 s ask Argo CD to re-read the repository instead of waiting for its 3-minute poll.
  query=$q
  if ((n++ % 6 == 0)); then query+=${query:+&}refresh=normal; fi
  code=$(curl -sS --proto '=https,http' -o "$body" -w '%{http_code}' -H @- "$url${query:+?$query}" 2>&1 <<<"Authorization: Bearer $TOKEN") || true
  # These won't fix themselves: a wrong token, an account without applications get, a wrong application name.
  case $code in 401|403|404) die "$APP: Argo CD answered $code ($(head -c 300 "$body")): check the token, its RBAC (applications, get) and the application name" ;; esac
  if [[ $code == 200 ]]; then
    app=$(<"$body")
    # Unless a sync ended between the start and this first answer: then that may be ours already.
    if $first; then
      before=$(jq -r --arg t0 "$started" "$key"' if (.status.operationState.finishedAt // "") >= $t0 then "" else (.status.history // [])[-1] // {} | key end' <<<"$app")
      first=false
    fi
    # Verdict: ok | failed:<why> | wait, plus a one-line state for the log.
    # This deploy is in the synced state once Argo CD synced this commit. With a digest, which shows that the change is
    # in it, also after a sync that finished after we began waiting: with a revision (Argo CD skipped straight to a newer
    # commit) it must have deployed something else than what was there; without one the image may have changed with no
    # commit. Health before that belongs to the previous deploy, and summary.images also lists old ReplicaSets, so
    # neither counts on its own.
    read -r verdict state < <(jq -r --arg d "$DIGEST" --arg r "$REVISION" --arg t0 "$started" --arg b "$before" "$key"'
      def at($r): .revision == $r or any(.revisions[]?; . == $r);
      .status as $s
      | ($s.sync.status // "?") as $sync | ($s.health.status // "?") as $health
      | ($s.sync // {} | key) as $rev | ($s.operationState // {}) as $op
      | (($r != "" and (($s.sync // {} | at($r)) or any($s.history[]?; at($r))))
         or ($d != "" and ($op.finishedAt // "") >= $t0 and ($r == "" or ($op.syncResult // {} | key) != $b))) as $ours
      | ($d == "" or any($s.summary.images[]?; contains($d))) as $image
      | (if $ours and $sync == "Synced" and $health == "Healthy" and $image then "ok"
         elif $ours and $sync == "Synced" and $health == "Degraded" then "failed:Degraded"
         elif ($op.phase == "Failed" or $op.phase == "Error") and $r != ""
              and (($op.syncResult // {} | at($r)) or ($op.operation.sync // {} | at($r)))
           then "failed:sync-\($op.phase)"
         else "wait" end)
      + " sync=\($sync) health=\($health) revision=\($rev[0:12]) this-deploy=\($ours) image=\($image)"
      + (if $op.message then " operation=\"\($op.message | gsub("\n"; " ") | .[0:200])\"" else "" end)' <<<"$app")
    echo "$APP: $state"
    case $verdict in
      ok)
        rev=$(jq -r "$key"' .status.sync // {} | key' <<<"$app")
        echo "revision=$rev" >>"$GITHUB_OUTPUT"
        echo "### Argo CD: $APP synced and healthy at \`${rev:0:12}\`" >>"$GITHUB_STEP_SUMMARY"
        exit 0 ;;
      failed:*) die "$APP: ${verdict#failed:} ($state)" ;;
    esac
  else
    state="API error: $code $(head -c 300 "$body")"
    echo "$APP: $state"
  fi
  ((SECONDS < deadline)) || die "$APP not synced and healthy on ${DIGEST:-$REVISION} after ${TIMEOUT}s; last: $state"
  sleep 5
done
