#!/usr/bin/env bash
# DORA metrics from GitHub deployments. A deployment's outcome is its statuses: any success = deployed, else any
# failure/error = failed, else still running (left out). Per environment, over the last DAYS days:
#   frequency        successful deployments, and per week;
#   lead time        median over every commit a successful deployment brought (compare with the previous successful
#                    one), from its committer date to the deployment's success status;
#   change failure   failed / (successful + failed): failed deploy runs, not incidents (GitHub doesn't know those);
#   time to restore  median from the first failure of a run of failures to the next success.
# ponytail: one API call per deployment (statuses) plus one compare per success; fine for hundreds a month.
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/common.sh"
: "${REPO:?repository is required}" "${TOKEN:?token is required}"
[[ $(forge) == github ]] || die "metrics/dora reads GitHub deployments, which Forgejo doesn't have"
[[ ${DAYS:-} =~ ^[1-9][0-9]*$ ]] || die "days must be a positive whole number, got '${DAYS:-}'"
API=${API_URL:-${GITHUB_API_URL:-https://api.github.com}}
since=$(jq -rn --argjson d "$DAYS" 'now - $d * 86400 | floor | todate')
get() { curl_ok -L --retry 3 -H @- -H 'Accept: application/vnd.github+json' "$API/repos/$REPO/$1" <<<"Authorization: Bearer $TOKEN"; }

all='[]'
for env in ${ENVIRONMENTS//,/ }; do
  # Newest first. Keep going past the window to the first success before it: the base for the oldest lead time.
  rows='[]' page=1 based=false
  while [[ $based == false ]]; do
    d=$(get "deployments?environment=$(jq -rn --arg e "$env" '$e|@uri')&per_page=100&page=$page")
    while IFS=$'\t' read -r id sha created; do
      st=$(get "deployments/$id/statuses?per_page=100")
      row=$(jq -c --arg id "$id" --arg sha "$sha" --arg c "$created" '
        (map(select(.state=="success")) | last) as $ok | (map(select(.state=="failure" or .state=="error")) | last) as $bad
        | {id: $id, sha: $sha, created: $c}
          + if $ok then {state: "success", at: $ok.created_at} elif $bad then {state: "failure", at: $bad.created_at}
            else {state: "running", at: $c} end' <<<"$st")
      rows=$(jq -c --argjson r "$row" '. + [$r]' <<<"$rows")
      if [[ $created < $since && $(jq -r .state <<<"$row") == success ]]; then based=true; break; fi
    done < <(jq -r '.[] | [.id, .sha, .created_at] | @tsv' <<<"$d")
    [[ $(jq length <<<"$d") == 100 ]] || break
    page=$((page + 1))
  done

  # Lead time: each in-window success against the previous success (oldest first).
  leads='[]' prev=''
  while IFS=$'\t' read -r sha at created; do
    if [[ -n $prev && $created > $since ]]; then
      if [[ $prev == "$sha" ]]; then dates='[]'
      elif ! dates=$(get "compare/$prev...$sha" | jq -c '[.commits[].commit.committer.date]'); then
        echo "::warning::$env: can't compare $prev...$sha (force-pushed?); its commits are left out of the lead time"
        dates='[]'
      fi
      leads=$(jq -c --argjson d "$dates" --arg at "$at" '. + [$d[] | ($at|fromdate) - (.|fromdate)]' <<<"$leads")
    fi
    prev=$sha
  done < <(jq -r 'map(select(.state=="success")) | sort_by(.at) | .[] | [.sha, .at, .created] | @tsv' <<<"$rows")

  m=$(jq -c --arg env "$env" --arg since "$since" --argjson days "$DAYS" --argjson leads "$leads" '
    def median: sort | if length == 0 then null else .[(length - 1) / 2 | floor] end;
    def hours: if . == null then null else . / 3600 * 100 | round / 100 end;
    map(select(.created >= $since and .state != "running")) | sort_by(.at)
    | (map(select(.state=="success")) | length) as $ok | (map(select(.state=="failure")) | length) as $bad
    # time to restore: first failure of each run of failures -> next success
    | (reduce .[] as $r ({down: null, out: []};
        if $r.state == "failure" then .down //= $r.at
        elif .down then .out += [($r.at|fromdate) - (.down|fromdate)] | .down = null else . end) | .out) as $restores
    | {environment: $env, deployments: $ok, failed: $bad, per_week: ($ok / $days * 7 * 10 | round / 10),
       lead_time_hours: ($leads | median | hours),
       change_failure_rate: (if $ok + $bad == 0 then null else $bad / ($ok + $bad) * 1000 | round / 1000 end),
       time_to_restore_hours: ($restores | median | hours)}' <<<"$rows")
  echo "$m"
  all=$(jq -c --argjson m "$m" '. + [$m]' <<<"$all")
done

echo "metrics=$all" >>"$GITHUB_OUTPUT"
jq -r --arg days "$DAYS" '
  def h: if . == null then "–" elif . < 1 then "\(. * 60 | round) min" elif . < 48 then "\(. * 10 | round / 10) h" else "\(. / 24 * 10 | round / 10) d" end;
  "### DORA metrics, last \($days) days",
  "",
  "| Environment | Deployments | Per week | Lead time (median) | Change failure rate | Time to restore (median) |",
  "|---|---|---|---|---|---|",
  (.[] | "| \(.environment) | \(.deployments) | \(.per_week) | \(.lead_time_hours | h) | \(if .change_failure_rate == null then "–" else "\(.change_failure_rate * 100 | round)% (\(.failed) failed)" end) | \(.time_to_restore_hours | h) |"),
  "",
  "From GitHub deployments: a failure is a failed deploy run, not an incident. Lead time runs from each commit to the deployment that shipped it."
' <<<"$all" >>"$GITHUB_STEP_SUMMARY"
