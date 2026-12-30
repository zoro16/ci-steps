#!/usr/bin/env bash
# Step outputs for action conditions:
#   forge=github|forgejo
#   code-scanning=true|false: whether this repository takes code scanning results (CodeQL, SARIF uploads). Checked only
#     when WHAT names what would use them ("SARIF upload", "CodeQL"). GitHub has code scanning on public repositories,
#     and on private ones only with GitHub Code Security; Forgejo has none. Without it WHAT is skipped with a warning:
#     the gates still apply, and findings stay in the job summary and annotations.
#   An answer that says neither (GitHub is down, a rate limit) is asked again, four times in all. After that CodeQL runs
#     in a public repository, which always has code scanning. In a private one it is skipped, with a warning: CodeQL's
#     licence covers private code only with Code Security, and a run must not fail for lack of it. A SARIF upload is
#     skipped too: its scan has gated already.
# Env: WHAT; GH_TOKEN, the job token (it needs security-events read, as the upload does); RETRY_DELAY (tests);
# GITHUB_EVENT_PATH says whether the repository is public.
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
f=$(forge) cs=false
if [[ -n ${WHAT:-} && $f != github ]]; then
  echo "::warning::$WHAT skipped: Forgejo has no code scanning (findings are in the job summary)"
elif [[ -n ${WHAT:-} ]]; then
  out=$(mktemp) try=1 delay=${RETRY_DELAY:-2}
  while :; do
    status=$(curl -sS --max-time 20 -o "$out" -w '%{http_code}' -H @- \
      -H 'Accept: application/vnd.github+json' \
      "${GITHUB_API_URL:-https://api.github.com}/repos/${GITHUB_REPOSITORY:?}/code-scanning/analyses?per_page=1" <<<"Authorization: Bearer ${GH_TOKEN:-}") || status=000
    msg=$(jq -r '.message // empty' "$out" 2>/dev/null | tr '\n' ' ' | cut -c1-300) || msg=''
    case $status in
      # 404: code scanning is available and nothing has been uploaded yet (a public repository's first run).
      200 | 404) answer=yes ;;
      # GitHub also answers 403 to a rate limit. No token (act): nothing could be uploaded.
      403) if [[ $msg == *'rate limit'* ]]; then answer=unknown; else answer=no; fi ;;
      *) if [[ -n ${GH_TOKEN:-} ]]; then answer=unknown; else answer=no; fi ;;
    esac
    [[ $answer == unknown && $try -lt 4 ]] || break
    echo "asking GitHub about code scanning: HTTP $status${msg:+ ($msg)}, trying again in ${delay}s"
    sleep "$delay"
    try=$((try + 1)) delay=$((delay * 2))
  done
  rm -f "$out"
  why="HTTP $status${msg:+: $msg}"
  case $answer in
    yes) cs=true ;;
    no) echo "::warning::$WHAT skipped: this repository has no code scanning ($why). Private repositories need GitHub Code Security; findings are in the job summary and annotations instead." ;;
    unknown)
      public=$(jq -r '.repository.private == false' "${GITHUB_EVENT_PATH:-/dev/null}" 2>/dev/null) || public=false
      if [[ $WHAT == CodeQL && $public == true ]]; then
        cs=true
        echo "::warning::GitHub didn't answer about code scanning ($why): running CodeQL, as public repositories have it"
      elif [[ $WHAT == CodeQL ]]; then
        echo "::warning::CodeQL skipped this time, so this run has no static analysis by CodeQL: GitHub didn't say whether this repository has code scanning ($why). If it has GitHub Code Security, run the job again."
      else
        echo "::warning::$WHAT skipped this time: GitHub didn't say whether this repository has code scanning ($why). The scan still gates; findings are in the job summary and annotations."
      fi ;;
  esac
fi
{ echo "forge=$f"; echo "code-scanning=$cs"; } >>"$GITHUB_OUTPUT"
