#!/usr/bin/env bash
# What Dependabot doesn't read: the tools in lib/tools.txt and the scanner images pinned by digest in the scripts.
# Lists those with a newer release that has been out for DAYS (30), and fails when there is one (outdated.yml runs
# this every week). Pre-releases and releases younger than 7 days don't count.
# Usage: test/outdated.sh [DAYS]; GH_TOKEN (optional) for GitHub's API. CI_STEPS_RELEASES: a directory with OWNER_REPO.json
# instead of the API (tests).
set -euo pipefail
cd "$(dirname "$0")/.."
days=${1:-30}
command -v jq >/dev/null || { echo "test/outdated.sh needs jq"; exit 1; }

# NAME VERSION OWNER/REPO: a tool's repository is in its URL, or here.
pins() {
  awk '$1 == "tool" { r = ""
    if ($4 ~ /^https:\/\/github\.com\//) { split($4, p, "/"); r = p[4] "/" p[5] }
    else if ($2 == "kubectl") r = "kubernetes/kubernetes"
    else if ($2 == "terraform") r = "hashicorp/terraform"
    if (r != "") print $2, $3, r }' lib/tools.txt
  local image repo
  while read -r image repo; do
    git grep -hoE "(^|[^a-z0-9./-])$image:[A-Za-z0-9._-]+@sha256:" -- '*.sh' '*.yml' ':!test' | sed -E "s#.*$image:([^@]+)@sha256:#$image \\1 $repo#"
  done <<'IMAGES' | sort -u
aquasec/trivy aquasecurity/trivy
ghcr.io/gitleaks/gitleaks gitleaks/gitleaks
ghcr.io/zizmorcore/zizmor zizmorcore/zizmor
rhysd/actionlint rhysd/actionlint
hadolint/hadolint hadolint/hadolint
goodwithtech/dockle goodwithtech/dockle
koalaman/shellcheck koalaman/shellcheck
moby/buildkit moby/buildkit
IMAGES
}

releases() { # OWNER/REPO
  if [[ -n ${CI_STEPS_RELEASES:-} ]]; then cat "$CI_STEPS_RELEASES/${1/\//_}.json"; return; fi
  curl -fsS --retry 3 --max-time 60 ${GH_TOKEN:+-H @-} "https://api.github.com/repos/$1/releases?per_page=20" <<<"Authorization: Bearer ${GH_TOKEN:-}"
}

check() { # NAME VERSION OWNER/REPO
  local name=$1 version=$2 repo=$3 line
  # The highest version, not the newest date: older lines still get releases. Seven days are Dependabot's cooldown.
  line=$(releases "$repo" | jq -r --arg v "$version" '
    def nums: [scan("[0-9]+") | tonumber];
    def age: (now - (.published_at | fromdateiso8601)) / 86400 | floor;
    [.[] | select((.draft or .prerelease | not) and age >= 7 and (.tag_name | test("^([a-z]+-)?v?[0-9]+(\\.[0-9]+)+$"))) | {v: (.tag_name | nums), tag: .tag_name, age: age}]
    | if length == 0 then error("no releases") else . end
    | map(select(.v > ($v | nums))) | if length == 0 then empty else "\(max_by(.v).tag) \(map(.age) | max)" end') \
    || { echo "FAIL: $name: could not read the releases of $repo"; return; }
  # Behind since the first release after the pinned one.
  if [[ -z $line ]]; then echo "ok: $name $version"
  elif ((${line#* } >= days)); then echo "OLD: $name $version -> ${line% *}, behind for ${line#* } days"
  else echo "ok: $name $version (${line% *} is out, ${line#* } days)"; fi
}

out=$(mktemp -d); trap 'rm -rf "$out"' EXIT
n=0
while read -r name version repo; do
  n=$((n + 1))
  check "$name" "$version" "$repo" >"$out/$n" &
done < <(pins)
wait
((n >= 15)) || { echo "FAIL: only $n pins found"; exit 1; }
sort "$out"/*
old=$(cat "$out"/* | grep -vc '^ok: ' || true)
echo "$n pins checked, $old to look at"
((old == 0))
