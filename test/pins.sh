#!/usr/bin/env bash
# Check that every "uses: owner/repo[/path]@<sha> # <tag>" (or, in Forgejo workflows, "uses: https://host/owner/repo...")
# names the commit the tag really points at,
# so a mistyped or invented SHA, or a comment that drifted from its SHA, fails CI.
set -euo pipefail
cd "$(dirname "$0")/.."
re='uses: (https://[A-Za-z0-9.-]+/)?([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)(/[^@ ]+)?@([0-9a-f]{40}) # (v[^ ]+)'
fail=0 n=0
seen=$'\n'  # the host/repo@sha@tag already checked, one per line
while IFS= read -r line; do
  [[ $line =~ $re ]] || continue
  host=${BASH_REMATCH[1]:-https://github.com/} repo=${BASH_REMATCH[2]} sha=${BASH_REMATCH[4]} tag=${BASH_REMATCH[5]}
  [[ $seen != *$'\n'"$host$repo@$sha@$tag"$'\n'* ]] || continue
  seen+="$host$repo@$sha@$tag"$'\n' n=$((n + 1))
  refs=$(git ls-remote "$host$repo" "refs/tags/$tag" "refs/tags/$tag^{}") || { echo "cannot reach $host$repo"; fail=1; continue; }
  # An annotated tag shows the tag object and, as ^{}, its commit; uses: must pin the commit.
  commit=$(awk '/\^\{\}$/ {c = $1} NR == 1 {f = $1} END {print c ? c : f}' <<<"$refs")
  if [[ $commit != "$sha" ]]; then echo "${line%%:*}: $repo@$sha is not $tag (that is ${commit:-no such tag})"; fail=1; fi
done < <(find . -name '*.yml' -type f -exec grep -HE 'uses: [^ ]+@[0-9a-f]{40}' {} + | sort)
echo "$n pinned action version(s) checked"
[[ $n -gt 0 ]] || { echo "found no pins: is the pattern broken?"; exit 1; }
exit $fail
