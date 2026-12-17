#!/usr/bin/env bash
# Check that every "uses: owner/repo[/path]@<sha> # <tag>" names the commit the tag really points at,
# so a mistyped or invented SHA, or a comment that drifted from its SHA, fails CI.
set -euo pipefail
cd "$(dirname "$0")/.."
re='uses: ([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)(/[^@ ]+)?@([0-9a-f]{40}) # (v[^ ]+)'
fail=0 n=0
declare -A seen
while IFS= read -r line; do
  [[ $line =~ $re ]] || continue
  repo=${BASH_REMATCH[1]} sha=${BASH_REMATCH[3]} tag=${BASH_REMATCH[4]}
  [[ -z ${seen[$repo@$sha@$tag]:-} ]] || continue
  seen[$repo@$sha@$tag]=1 n=$((n + 1))
  refs=$(git ls-remote "https://github.com/$repo" "refs/tags/$tag" "refs/tags/$tag^{}") || { echo "cannot reach $repo"; fail=1; continue; }
  # An annotated tag shows the tag object and, as ^{}, its commit; uses: must pin the commit.
  commit=$(awk '/\^\{\}$/ {c = $1} NR == 1 {f = $1} END {print c ? c : f}' <<<"$refs")
  if [[ $commit != "$sha" ]]; then echo "${line%%:*}: $repo@$sha is not $tag (that is ${commit:-no such tag})"; fail=1; fi
done < <(grep -rE --include='*.yml' 'uses: [^ ]+@[0-9a-f]{40}' . | sort)
echo "$n pinned action version(s) checked"
[[ $n -gt 0 ]] || { echo "found no pins: is the pattern broken?"; exit 1; }
exit $fail
