#!/usr/bin/env bash
# Step outputs for action conditions:
#   forge=github|forgejo
#   code-scanning=true|false: whether this repository takes code scanning results (CodeQL, SARIF uploads). Checked only
#     when WHAT names what would use them ("SARIF upload", "CodeQL"). GitHub has code scanning on public repositories,
#     and on private ones only with GitHub Code Security; Forgejo has none. Without it WHAT is skipped with a warning:
#     the gates still apply, and findings stay in the job summary and annotations.
# Env: WHAT; GH_TOKEN, the job token (it needs security-events read, as the upload does).
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
f=$(forge) cs=false
if [[ -n ${WHAT:-} && $f != github ]]; then
  echo "::warning::$WHAT skipped: Forgejo has no code scanning (findings are in the job summary)"
elif [[ -n ${WHAT:-} ]]; then
  out=$(mktemp)
  status=$(curl -sS --max-time 20 --retry 2 -o "$out" -w '%{http_code}' -H "Authorization: Bearer ${GH_TOKEN:-}" \
    -H 'Accept: application/vnd.github+json' \
    "${GITHUB_API_URL:-https://api.github.com}/repos/${GITHUB_REPOSITORY:?}/code-scanning/analyses?per_page=1") || status=000
  case $status in
    # 404: code scanning is available and nothing has been uploaded yet (a public repository's first run).
    200|404) cs=true ;;
    *) msg=$(jq -r '.message // empty' "$out" 2>/dev/null || true)
       echo "::warning::$WHAT skipped: this repository has no code scanning (HTTP $status${msg:+: $msg}). Private repositories need GitHub Code Security; findings are in the job summary and annotations instead." ;;
  esac
  rm -f "$out"
fi
{ echo "forge=$f"; echo "code-scanning=$cs"; } >>"$GITHUB_OUTPUT"
