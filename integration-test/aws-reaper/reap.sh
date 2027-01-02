#!/usr/bin/env bash
# Sweep a sandbox AWS account with aws-nuke: a dry run unless DRY_RUN=false.
# Before aws-nuke runs: the session must be an assumed role in ACCOUNT_ID, ACCOUNT_ID must not be in BLOCKLIST, and
# every resource type named in KEEP or EXCLUDE must be one aws-nuke knows (a typo would keep nothing). The config is
# written as JSON (YAML reads it), so no value can break out of its quoting. aws-nuke then does its own checks too:
# the account must be the one in the config, have an alias, and the alias must not contain "prod".
# Env: ACCOUNT_ID, BLOCKLIST, REGIONS, KEEP, KEEP_TAG, EXCLUDE, DRY_RUN; AWS_NUKE_BIN (tests: aws-nuke to run).
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/common.sh"
set -euo pipefail
[[ ${ACCOUNT_ID:-} =~ ^[0-9]{12}$ ]] || die "account-id must be a 12-digit AWS account id, not '${ACCOUNT_ID:-}'"
DRY_RUN=${DRY_RUN:-true} KEEP_TAG=${KEEP_TAG:-ci-steps-keep}
[[ $DRY_RUN == true || $DRY_RUN == false ]] || die "dry-run must be true or false, not '$DRY_RUN'"
[[ $KEEP_TAG =~ ^[A-Za-z0-9_.:/=+@-]{1,128}$ ]] || die "keep-tag '$KEEP_TAG' is not a tag key"
# Space or line separated lists, split on whitespace only (no globbing).
blocked=() regions=() excluded=()
IFS=$' \t\n' read -rd '' -a blocked <<<"${BLOCKLIST:-}" || true
IFS=$' \t\n' read -rd '' -a regions <<<"${REGIONS:-}" || true
IFS=$' \t\n' read -rd '' -a excluded <<<"${EXCLUDE:-}" || true
((${#blocked[@]})) || die "blocklist is empty: name at least one account never to touch (production, the management account)"
for a in "${blocked[@]}"; do
  [[ $a =~ ^[0-9]{12}$ ]] || die "blocklist: '$a' is not a 12-digit account id"
  [[ $a != "$ACCOUNT_ID" ]] || die "account-id $ACCOUNT_ID is in the blocklist"
done

# The session: in the sandbox account, as a role (which is kept, or the sweep would cut its own branch).
command -v aws >/dev/null || die "the aws CLI is not installed"
ident=$(aws sts get-caller-identity --output json 2>&1) || die "no AWS session (run auth/aws first): $ident"
account=$(jq -r '.Account // empty' <<<"$ident") arn=$(jq -r '.Arn // empty' <<<"$ident")
[[ $account == "$ACCOUNT_ID" ]] || die "the session is in account ${account:-?}, not the sandbox $ACCOUNT_ID: nothing was swept"
[[ $arn =~ ^arn:aws[a-z-]*:sts::[0-9]{12}:assumed-role/([A-Za-z0-9+=,.@_-]+)/ ]] \
  || die "the session is $arn, not an assumed role: run auth/aws with the sandbox's reaper role"
role=${BASH_REMATCH[1]}

((${#regions[@]})) || regions=("${AWS_REGION:-${AWS_DEFAULT_REGION:-}}" global)
for r in "${regions[@]}"; do
  [[ $r =~ ^(all|global|[a-z]{2}(-[a-z]+)+-[0-9]+)$ ]] || die "region '$r' is not an AWS region, global or all (set regions, or AWS_REGION with auth/aws)"
done

if [[ -n ${AWS_NUKE_BIN:-} ]]; then nuke=$AWS_NUKE_BIN; else tool_fetch aws-nuke; nuke=$TOOL_BIN; fi
tmp=$(mktemp -d "${RUNNER_TEMP:?}/aws-reaper.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
"$nuke" resource-types 2>/dev/null | awk '$2 == "native" { print $1 }' >"$tmp/types"
[[ -s $tmp/types ]] || die "aws-nuke listed no resource types"
known() { grep -qxF -- "$1" "$tmp/types"; }

# Filters (what to keep): the role, its policies, the GitHub OIDC provider, the keep tag (a kept role keeps its
# policies too: aws-nuke gives a role policy its role's tags as tag:role:KEY), then the keep lines.
jq -n --arg role "$role" --arg tag "$KEEP_TAG" '{
  __global__: [{property: "tag:\($tag)", value: "true"}],
  IAMRole: [{property: "Name", value: $role}],
  IAMRolePolicy: [{property: "role:RoleName", value: $role}, {property: "tag:role:\($tag)", value: "true"}],
  IAMRolePolicyAttachment: [{property: "RoleName", value: $role}, {property: "tag:role:\($tag)", value: "true"}],
  IAMOpenIDConnectProvider: [{type: "contains", value: "token.actions.githubusercontent.com"}]}' >"$tmp/filters.json"
# Its customer-managed policies too: aws-nuke deletes a policy's old versions, and then AWS refuses the one in use.
if attached=$(aws iam list-attached-role-policies --role-name "$role" --output json 2>&1); then
  jq --argjson p "$(jq -c --arg a ":$ACCOUNT_ID:" '[.AttachedPolicies[]? | .PolicyArn | select(contains($a)) | {property: "ARN", value: .}]' <<<"$attached")" \
    'if $p == [] then . else .IAMPolicy = $p end' "$tmp/filters.json" >"$tmp/f" && mv "$tmp/f" "$tmp/filters.json"
else
  echo "::warning::can't list the policies of role $role ($(head -c 200 <<<"$attached" | tr '\n' ' ')). If it has a managed policy of this account, tag that $KEEP_TAG=true, or the sweep fails on it."
fi
while IFS= read -r line; do
  [[ $line =~ ^[[:space:]]*(#.*)?$ ]] && continue
  [[ $line =~ ^[[:space:]]*([A-Za-z0-9]+)[[:space:]]+(.*[^[:space:]])[[:space:]]*$ ]] || die "keep: bad line '$line' (want: <resource type> <name>)"
  type=${BASH_REMATCH[1]} value=${BASH_REMATCH[2]}
  known "$type" || die "keep: '$type' is not an aws-nuke resource type (aws-nuke resource-types lists them)"
  kind=exact
  [[ $value != *'*'* ]] || kind=glob
  jq --arg t "$type" --arg k "$kind" --arg v "$value" '.[$t] += [{type: $k, value: $v}]' "$tmp/filters.json" >"$tmp/f" && mv "$tmp/f" "$tmp/filters.json"
done <<<"${KEEP:-}"
for x in ${excluded[@]+"${excluded[@]}"}; do known "$x" || die "exclude: '$x' is not an aws-nuke resource type"; done

cfg=$tmp/config.yaml
jq -n --arg a "$ACCOUNT_ID" --slurpfile f "$tmp/filters.json" --args '$ARGS.positional as $p | {
  blocklist: ($p | map(select(startswith("b:")) | ltrimstr("b:"))),
  regions: ($p | map(select(startswith("r:")) | ltrimstr("r:"))),
  accounts: {($a): ({presets: ["ci-steps"]} + (($p | map(select(startswith("x:")) | ltrimstr("x:"))) as $x
    | if ($x | length) > 0 then {"resource-types": {excludes: $x}} else {} end))},
  presets: {"ci-steps": {filters: $f[0]}}}' \
  "${blocked[@]/#/b:}" "${regions[@]/#/r:}" ${excluded[@]+"${excluded[@]/#/x:}"} >"$cfg"

mode=$([[ $DRY_RUN == true ]] && echo 'dry run' || echo 'REMOVING')
echo "aws-nuke on $ACCOUNT_ID (${regions[*]}), $mode; kept: role $role, the GitHub OIDC provider, tag $KEEP_TAG=true$(grep -c . <<<"${KEEP:-}" | awk '$1 > 0 { printf ", %d keep line(s)", $1 }')"
# --max-wait-retries: a resource still being deleted after about 240 rounds (5 s apart, 20 minutes or more) ends the
# run, instead of aws-nuke waiting for it forever.
args=(run --config "$cfg" --no-prompt --prompt-delay 3 --max-wait-retries 240 --quiet --log-disable-colors)
[[ $DRY_RUN == true ]] || args+=(--no-dry-run)
status=0
"$nuke" "${args[@]}" >"$tmp/log" 2>&1 || status=$?
cat "$tmp/log"
scan=$(grep -oE 'Scan complete: [0-9]+ total, [0-9]+ nukeable, [0-9]+ filtered' "$tmp/log" | tail -1) || scan=''
done_=$(grep -oE 'Nuke complete: [0-9]+ failed, [0-9]+ skipped, [0-9]+ finished' "$tmp/log" | tail -1) || done_=''
found=$(sed -E 's/.* ([0-9]+) nukeable.*/\1/' <<<"$scan")
# Resources that could not be removed: aws-nuke stops with "failed" and lists them after this line, with no summary.
failed=$(awk '/There are resources in failed state/ { on = 1; next } on && / - failed$/ { n++ } END { print n + 0 }' "$tmp/log")
# A type it could not list counts as having no resources, and the run ends well: say which.
not_listed=$(grep -E 'listing failed|item queue is full' "$tmp/log") || not_listed=''
unlisted=$(grep -oE 'resource_type="?[A-Za-z0-9]+' <<<"$not_listed" | sed 's/.*[="]//' | sort -u | tr '\n' ' ') || unlisted=''
unlisted=${unlisted% }
{ echo "found=${found:-0}"; echo "failed=$failed"; echo "unlisted=$unlisted"; } >>"$GITHUB_OUTPUT"
if [[ -n ${GITHUB_STEP_SUMMARY:-} ]]; then
  {
    echo "### aws-nuke on $ACCOUNT_ID ($mode)"
    echo "${scan:-no scan result}${done_:+. $done_}"
    [[ -z $unlisted ]] || printf '\n**Not listed**, so what is left of these types is not known: %s\n\n' "$unlisted"
    if grep -qE ' - (would remove|removed|failed)' "$tmp/log"; then
      echo '<details><summary>Resources</summary>' && echo && echo '```'
      grep -E ' - (would remove( after dependencies)?|removed|failed)$' "$tmp/log" \
        | awk '!seen[$0]++ { n++; if (n <= 300) print } END { if (n > 300) print "... and " n - 300 " more: see the log" }'
      echo '```' && echo '</details>'
    fi
  } >>"$GITHUB_STEP_SUMMARY"
fi
((failed == 0)) || die "$failed resource(s) could not be removed (listed above, each followed by its reason)"
((status == 0)) || die "aws-nuke failed (exit $status)$(grep -iE 'error|abort' "$tmp/log" | tail -1 | sed 's/^/: /')"
[[ -n $scan ]] || die "aws-nuke reported no scan result"
if [[ -n $not_listed ]]; then
  # Some services can't be listed in every account (closed to new customers, not subscribed), so this alone only warns.
  ! grep -qE 'ExpiredToken|InvalidClientTokenId' <<<"$not_listed" || die "the AWS session ended during the scan: $unlisted not listed. Give the role a longer session (role-duration-seconds of auth/aws)."
  [[ $scan != 'Scan complete: 0 total,'* ]] || die "aws-nuke could list nothing: may the role read the account?"
  echo "::warning::aws-nuke could not list ${unlisted:-every resource}: resources of these types may be left. Give the role the permission to list them, or name them in exclude."
fi
echo "${scan}${done_:+; $done_}"
