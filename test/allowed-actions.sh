#!/usr/bin/env bash
# Every action a workflow or composite action here calls is this repository's own (./…, $/… or zoro16/ci-steps/…), a
# container (docker://…), or a repository listed in .github/allowed-actions.txt. Each listed one must still be used,
# and must say who maintains it. Usage: test/allowed-actions.sh [ROOT] [LIST] (default: this repository and its list).
# Generated fixtures (.ci-steps-fixtures, with workflows that call made-up actions on purpose) aren't checked.
set -euo pipefail
root=${1:-$(cd "$(dirname "$0")/.." && pwd)}
list=${2:-$root/.github/allowed-actions.txt}
[[ -f $list ]] || { echo "no allowlist at $list"; exit 1; }
shown=${list#"$root"/}

fail=0 allowed='' used=''  # newline-separated keys (no associative arrays: macOS has bash 3.2)
has() { grep -qxF -- "$2" <<<"$1"; }
while IFS= read -r line; do
  line=${line%%#*}
  read -r repo why <<<"$line" || true
  [[ -n ${repo:-} ]] || continue
  key=$(tr '[:upper:]' '[:lower:]' <<<"$repo")
  [[ $key =~ ^([a-z0-9.-]+\.[a-z]+/)?[a-z0-9_.-]+/[a-z0-9_.-]+$ ]] || { echo "$shown: '$repo' is not owner/repo or host/owner/repo"; fail=1; continue; }
  [[ -n ${why:-} ]] || { echo "$shown: $repo: say who maintains it"; fail=1; }
  ! has "$allowed" "$key" || { echo "$shown: $repo is listed twice"; fail=1; }
  allowed+="$key"$'\n'
done <"$list"

n=0
while IFS= read -r hit; do
  file=${hit%%:*} rest=${hit#*:} lineno=${rest%%:*} ref=${rest#*:}
  ref=$(sed -E 's/^[[:space:]]*(-[[:space:]]*)?uses:[[:space:]]*//; s/[[:space:]]*(#.*)?$//; s/^["'\'']//; s/["'\'']$//' <<<"$ref")
  case $ref in
    ./* | \$/* | docker://*) continue ;;
  esac
  ref=${ref%%@*}
  if [[ $ref =~ ^https://([^/]+)/([^/]+)/([^/]+) ]]; then
    key="${BASH_REMATCH[1]}/${BASH_REMATCH[2]}/${BASH_REMATCH[3]}"
  elif [[ $ref =~ ^([^/]+)/([^/]+) ]]; then
    key="${BASH_REMATCH[1]}/${BASH_REMATCH[2]}"
  else
    echo "${file#"$root"/}:$lineno: can't read the action in 'uses: $ref'"; fail=1; continue
  fi
  key=$(tr '[:upper:]' '[:lower:]' <<<"$key")
  [[ $key == zoro16/ci-steps ]] && continue
  n=$((n + 1))
  if has "$allowed" "$key"; then
    used+="$key"$'\n'
  else
    echo "${file#"$root"/}:$lineno: $key is not in $shown: replace it with a script, or add it there with who maintains it"
    fail=1
  fi
done < <(find "$root" \( -name .git -o -name .claude -o -name .ci-steps-fixtures -o -name node_modules \) -prune -o -type f \( -name '*.yml' -o -name '*.yaml' \) \
  -exec grep -nE '^[[:space:]]*(-[[:space:]]*)?uses:[[:space:]]*[^[:space:]]' /dev/null {} + | sort)

while IFS= read -r key; do
  [[ -z $key ]] || has "$used" "$key" || { echo "$shown: $key is listed but nothing uses it: remove it"; fail=1; }
done <<<"$allowed"
echo "$n third-party uses: checked against $(grep -c . <<<"$allowed" || true) allowed actions"
exit $fail
