#!/usr/bin/env bash
# sarif-report.sh SARIF TITLE: show a scanner's SARIF findings without code scanning (private repositories without
# GitHub Code Security, Forgejo): a table in the step summary and, with ANNOTATE=true, file/line annotations on the
# run and pull request (GitHub shows at most 10 per level and step; the table has the rest).
# Env: PREFIX (path of the scanned directory inside the repository, for annotation paths), ANNOTATE (default false),
# MAX_ROWS (default 100).
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
sarif=${1:?sarif file}; title=${2:?title}
[[ -f $sarif ]] || exit 0
prefix=${PREFIX:-}; [[ -z $prefix || $prefix == . ]] && prefix='' || prefix=${prefix%/}/
rows=$(jq -c --arg p "$prefix" '
  [.runs[]? | (.tool.driver.rules // []) as $rules | .results[]?
   | (.ruleIndex // -1) as $i
   | {level: (.level // (if $i >= 0 then $rules[$i].defaultConfiguration.level else null end) // "warning"),
      rule: (.ruleId // "?"),
      file: (.locations[0].physicalLocation.artifactLocation.uri // "" | sub("^file://"; "") | sub("^\\./"; "")),
      line: (.locations[0].physicalLocation.region.startLine // 0),
      msg: (.message.text // "" | gsub("[\r\n]+"; " "))}
   | .file = (if .file == "" then "" else $p + .file end)]' "$sarif") || { echo "::warning::could not read $sarif"; exit 0; }
n=$(jq length <<<"$rows")
{
  echo "### $title: $n finding(s)"
  if (( n > 0 )); then
    echo; echo '| Level | Rule | Location | Message |'; echo '|---|---|---|---|'
    jq -r --argjson max "${MAX_ROWS:-100}" '.[:$max][] | "| \(.level) | `\(.rule)` | \(if .file == "" then "" else "`\(.file)\(if .line > 0 then ":\(.line)" else "" end)`" end) | \(.msg[:200] | gsub("\\|"; "\\|")) |"' <<<"$rows"
    (( n <= ${MAX_ROWS:-100} )) || echo "| … | | | $((n - ${MAX_ROWS:-100})) more in the SARIF |"
  fi
} >>"${GITHUB_STEP_SUMMARY:-/dev/null}"
if [[ ${ANNOTATE:-false} == true ]]; then
  # Workflow commands: the message must not contain newlines; % and the separators are escaped.
  jq -r '.[] | select(.file != "")
    | (if .level == "error" then "error" elif .level == "note" or .level == "none" then "notice" else "warning" end) as $l
    | def esc: gsub("%"; "%25") | gsub("\r"; "%0D") | gsub("\n"; "%0A");
      def prop: esc | gsub(":"; "%3A") | gsub(","; "%2C");
    "::\($l) file=\(.file | prop),line=\([.line, 1] | max),title=\(.rule | prop)::\(.msg | esc)"' <<<"$rows"
fi
echo "$title: $n finding(s) in $sarif"
