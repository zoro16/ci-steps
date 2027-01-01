#!/usr/bin/env bash
# List the known vulnerabilities of the NuGet packages in use; fail on those at or above LEVEL.
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/common.sh"
[[ $LEVEL =~ ^(low|moderate|high|critical)$ ]] || die "fail-on must be low|moderate|high|critical"
rc=0
report=$(dotnet list package --vulnerable --include-transitive --format json) || rc=$?
# A source that could not be asked (no vulnerability data, no network, no login) is a "problem" in the report. Only those
# of level error also set the exit code.
problems=$(jq -r '.problems[]? | "\(.level // "error"): \(.project // "") \(.text // "")"' <<<"$report") || { echo "$report"; die "dotnet list package failed (exit $rc)"; }
if [[ -n $problems ]]; then
  echo "$problems"
  ! grep -q '^error' <<<"$problems" || die "dotnet could not check every project: $(grep -m1 '^error' <<<"$problems")"
  echo "::warning::dotnet list package: $(head -1 <<<"$problems")"
fi
[[ $rc == 0 ]] || { echo "$report"; die "dotnet list package failed (exit $rc)"; }
# One line per finding: rank (0 low ... 3 critical; a severity we don't know counts as critical), then what it is.
found=$(jq -r '["low", "moderate", "high", "critical"] as $s | .projects[] | .path as $p | .frameworks[]?
  | (.topLevelPackages[]?, .transitivePackages[]?) | .id as $id | .resolvedVersion as $v | .vulnerabilities[]?
  | (.severity | tostring | ascii_downcase) as $sev | ($s | index($sev)) as $i
  | "\(if $i == null then 3 else $i end) \($p): \($id) \($v) \(.severity) \(.advisoryurl)"' <<<"$report")
min=0; for s in low moderate high critical; do [[ $s != "$LEVEL" ]] || break; min=$((min + 1)); done
if [[ -n $found ]]; then cut -d' ' -f2- <<<"$found"; fi
n=$(awk -v m="$min" 'NF && $1 >= m { n++ } END { print n + 0 }' <<<"$found")
[[ $n == 0 ]] || die "$n vulnerable package(s) at or above $LEVEL"
echo "No vulnerable packages at or above $LEVEL"
