#!/usr/bin/env bash
# Post a status message to each webhook in $WEBHOOKS, in the format its app expects.
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/common.sh"
set -euo pipefail
: "${TITLE:?}"
JOBS=${JOBS:-'{}'}
results=$(jq -r 'to_entries[] | select(.value.result == "failure" or .value.result == "cancelled") | "\(.key): \(.value.result)"' <<<"$JOBS") \
  || die "jobs must be the JSON of needs, e.g. \${{ toJSON(needs) }}"
skipped=$(jq -r '[to_entries[] | select(.value.result == "skipped") | .key] | join(", ")' <<<"$JOBS")
if [[ -z $STATUS ]]; then
  [[ $(jq length <<<"$JOBS") != 0 ]] || die "set status, or jobs (\${{ toJSON(needs) }} in a job with needs): without one there is no outcome to report"
  case $results in
    *': failure'*) STATUS=failure ;;
    *': cancelled'*) STATUS=cancelled ;;
    *) if jq -e 'all(.[]; .result == "skipped")' <<<"$JOBS" >/dev/null; then STATUS=skipped; else STATUS=success; fi ;;
  esac
fi
results+=${skipped:+${results:+$'\n'}skipped: $skipped}
DETAILS=$DETAILS${DETAILS:+${results:+$'\n'}}$results

case $STATUS in
  success) icon=✅ color=Good ;;
  failure) icon=❌ color=Attention ;;
  cancelled | skipped) icon=⚪ color=Default ;;
  *) die "status must be success, failure, cancelled or skipped, not '$STATUS'" ;;
esac
url=${URL:-$GITHUB_SERVER_URL/$GITHUB_REPOSITORY/actions/runs/$GITHUB_RUN_ID}
text="$icon $TITLE: $STATUS"

payload() { # kind
  jq -nc --arg kind "$1" --arg text "$text" --arg title "$TITLE" --arg status "$STATUS" --arg details "$DETAILS" \
    --arg url "$url" --arg color "$color" --arg repo "${GITHUB_REPOSITORY:-}" --arg ref "${GITHUB_REF:-}" \
    --arg sha "${GITHUB_SHA:-}" --arg workflow "${GITHUB_WORKFLOW:-}" '
    ($details | if . == "" then "" else "\n" + . end) as $more |
    if $kind == "slack" then {text: "\($text)\($more)\n<\($url)|View run>"}
    elif $kind == "google-chat" then {text: "\($text)\($more)\n<\($url)|View run>"}
    elif $kind == "discord" then {content: "\($text)\($more)\n[View run](\($url))"}
    elif $kind == "teams" then {type: "message", attachments: [{contentType: "application/vnd.microsoft.card.adaptive",
      content: {"$schema": "http://adaptivecards.io/schemas/adaptive-card.json", type: "AdaptiveCard", version: "1.4",
        body: ([{type: "TextBlock", text: $text, weight: "Bolder", color: $color, wrap: true}]
          + (if $details == "" then [] else [{type: "TextBlock", text: $details, wrap: true}] end)),
        actions: [{type: "Action.OpenUrl", title: "View run", url: $url}]}}]}
    else {status: $status, title: $title, details: $details, url: $url, repository: $repo, ref: $ref, sha: $sha,
      workflow: $workflow}
    end'
}

sent=0 n=0
while IFS= read -r line; do
  line=${line%%[[:space:]]#*}  # a trailing ' # comment'
  line=${line//[[:space:]]/}
  [[ -n $line ]] || continue
  n=$((n + 1))
  mask "$line"
  if [[ $line =~ ^(slack|teams|google-chat|discord|json)=(https?://.+)$ ]]; then
    kind=${BASH_REMATCH[1]} hook=${BASH_REMATCH[2]}
  else
    hook=$line host=${line#*://} host=${host%%[/:?]*}
    case $host in
      hooks.slack.com) kind=slack ;;
      *.webhook.office.com | *.logic.azure.com | *.powerplatform.com) kind=teams ;;
      chat.googleapis.com) kind=google-chat ;;
      discord.com | discordapp.com) kind=discord ;;
      *) kind=json ;;
    esac
  fi
  # The URL is the credential: never print it, only its position and kind, and give it to curl on stdin, as a config
  # line (in which \ and " are escaped).
  hook=${hook//\\/%5C} hook=${hook//\"/%22}
  if curl -fsS -o /dev/null --retry 3 --retry-all-errors --max-time 30 \
    -H 'Content-Type: application/json' --data-binary "$(payload "$kind")" -K - 2>/dev/null <<<"url = \"$hook\""; then
    sent=$((sent + 1))
  else
    echo "::warning::webhook $n ($kind) did not accept the message"
  fi
done <<<"$WEBHOOKS"

(( n > 0 )) || echo "no webhooks set: nothing to notify"
echo "sent=$sent" >>"$GITHUB_OUTPUT"
