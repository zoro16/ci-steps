#!/usr/bin/env bash
# Run .github/workflows/self-test.yml and test/workflows/*.yml (act only) locally with nektos/act, reusing every
# download between runs.
#   test/act.sh                # every job
#   test/act.sh node ci-ruby   # some jobs
# Persistent caches (delete a directory to reset it):
#   ~/.cache/act        action repos, fetched once (--action-offline-mode never re-fetches them)
#   ~/.cache/actcache   act's actions/cache server: npm cache, buildx gha layer cache
#   act-toolcache       docker volume act mounts at /opt/hostedtoolcache: Node
#   $CI_STEPS_CACHE     Trivy DB, tool binaries (lib/tools.txt), .NET SDK (default ~/.cache/ci-steps)
# Env: ACT (act binary, default act), ACT_IMAGE (runner image).
set -euo pipefail
cd "$(dirname "$0")/.."
ACT=${ACT:-act}
IMAGE=${ACT_IMAGE:-ghcr.io/catthehacker/ubuntu:act-24.04}
WFS=(.github/workflows/self-test.yml test/workflows/*.yml)
cache=${CI_STEPS_CACHE:-$HOME/.cache/ci-steps}
actions=$HOME/.cache/act
mkdir -p "$cache/dotnet" "$cache/logs"
docker image inspect "$IMAGE" >/dev/null 2>&1 || docker pull "$IMAGE"

# act clones a repo once per sub-action path. codeql-action is ~800 MB and used as init, analyze and
# upload-sarif, so copy one finished clone to the other two paths instead of cloning it three times.
# ponytail: hard-coded to codeql-action; generalise if another large multi-action repo shows up.
sha=$(find . -name '*.yml' -type f -exec grep -hoE 'github/codeql-action/[a-z-]+@[0-9a-f]{40}' {} + | head -1 | sed 's/.*@//')
src=$(find "$actions" -maxdepth 1 -name "github-codeql-action-*@$sha" 2>/dev/null | head -1)
if [[ -n $src ]]; then
  for p in init analyze upload-sarif; do
    [[ -e $actions/github-codeql-action-$p@$sha ]] || cp -a "$src" "$actions/github-codeql-action-$p@$sha"
  done
fi

# The standard pipelines call this repo's actions as zoro16/ci-steps/<path>@v1. act's --local-repository would
# switch it to in-memory clones of every action (codeql-action alone exhausts RAM), so instead: snapshot the working
# tree into a throwaway git repo tagged v1, and point act's offline cache entry for each such action at it.
self=$cache/self-snapshot
rm -rf "$self" && mkdir -p "$self"
while IFS= read -r -d '' f; do
  # Skips files deleted but not yet staged, and the top-level .gitignore: act deletes an action's .gitignore before
  # copying it, and with every action pointing at this one snapshot, parallel jobs race on that delete.
  if [[ -e $f && $f != .gitignore ]]; then mkdir -p "$self/$(dirname "$f")" && cp -- "$f" "$self/$f"; fi
done < <(git ls-files -z --cached --others --exclude-standard)
git -C "$self" init -q && git -C "$self" add -A
git -C "$self" -c user.name=act -c user.email=act@localhost commit -qm snapshot && git -C "$self" tag v1
while IFS= read -r path; do
  ln -sfn "$self" "$actions/zoro16-ci-steps-${path//\//-}@v1"
done < <(grep -rhoE 'zoro16/ci-steps/[a-z/-]+@v1' .github/workflows | sed -E 's#zoro16/ci-steps/(.*)@v1#\1#' | sort -u)
# Reusable workflows calling zoro16/ci-steps/.github/workflows/x.yml@v1 (ci.yml, cd.yml, release.yml) are cloned
# per repository and ref, not per path.
ln -sfn "$self" "$actions/zoro16-ci-steps@v1"

# act 0.2.99's artifact server speaks only the v4 artifact protocol: it rejects upload-artifact v7's mime_type field.
# The workflows pin the latest versions, so serve v4's code under the pinned SHAs: a fresh repo holding v4's files,
# with a tag named after the pinned SHA (act tries the SHA as a commit, then as a ref name).
# ponytail: delete when act's artifact server accepts upload-artifact v7.
act_v4() { # action v4-sha
  local pinned dir
  pinned=$(grep -rhoE "actions/$1@[0-9a-f]{40}" .github/workflows | head -1 | sed 's/.*@//')
  [[ -n $pinned ]] || return 0
  dir=$actions/actions-$1@$pinned
  [[ $(git -C "$dir" log -1 --format=%s 2>/dev/null) == "v4 $2" ]] && return 0
  rm -rf "$dir" && mkdir -p "$dir"
  curl -fsSL "https://github.com/actions/$1/archive/$2.tar.gz" | tar -xz --strip-components=1 -C "$dir"
  git -C "$dir" init -q && git -C "$dir" add -A
  git -C "$dir" -c user.name=act -c user.email=act@localhost commit -qm "v4 $2" && git -C "$dir" tag "$pinned"
}
act_v4 upload-artifact ea165f8d65b6e75b540449e92b4886f43607fa02   # v4.6.2
act_v4 download-artifact d3f86a106a0bac45b974a628896c90dbdf5c8093 # v4.3.0

act_args=(push --bind --pull=false --action-offline-mode -P "ubuntu-latest=$IMAGE"
  --artifact-server-path "$cache/artifacts"
  --container-options "-v $cache:$cache"
  --env "CI_STEPS_CACHE=$cache" --env "DOTNET_INSTALL_DIR=$cache/dotnet")

jobs=("$@")
[[ ${#jobs[@]} -gt 0 ]] || while IFS= read -r j; do jobs+=("$j"); done < <(for w in "${WFS[@]}"; do yq -r '.jobs | keys | .[]' "$w"; done)
# Release steps rewrite versions in the fixtures (package.json, Cargo.toml, version.rb) and setup/build steps leave
# ignored files (vendor/bundle, target, bin/obj, .terraform) owned by the container's root. After each job, restore
# the fixture files the job changed (never ones you had already changed) and remove ignored files in test/fixtures.
tidy_fixtures() {
  local f
  while IFS= read -r f; do
    grep -qxF "$f" <<<"$1" || git checkout -q -- "$f"
  done < <(git diff --name-only -- test/fixtures)
  docker run --rm -v "$PWD:$PWD" -w "$PWD" "$IMAGE" git -c safe.directory='*' clean -fdXq test/fixtures
}

failed=0
for job in ${jobs[@]+"${jobs[@]}"}; do
  WF=$(grep -l "^  $job:\$" "${WFS[@]}" | head -1)
  [[ -n $WF ]] || { echo "FAIL  $job  (no such job)"; failed=1; continue; }
  # Matrix legs run one at a time: under act they share the host network (and ports).
  legs=(); while IFS= read -r l; do legs+=("$l"); done < <(yq -r ".jobs.\"$job\".strategy.matrix.include[]? | to_entries | .[0] | .key + \":\" + .value" "$WF")
  [[ ${#legs[@]} -gt 0 ]] || legs=('')
  for leg in "${legs[@]}"; do
    name=$job${leg:+-${leg#*:}}
    log=$cache/logs/$name.log
    dirty=$(git diff --name-only -- test/fixtures)
    if "$ACT" "${act_args[@]}" -W "$WF" -j "$job" ${leg:+--matrix "$leg"} >"$log" 2>&1; then
      echo "ok    $name"
    else
      echo "FAIL  $name  (log: $log)"
      failed=1
    fi
    tidy_fixtures "$dirty"
  done
done
exit $failed
