#!/usr/bin/env bash
# Run .github/workflows/self-test.yml locally with nektos/act, reusing every download between runs.
#   test/act.sh                # every job
#   test/act.sh node docker    # some jobs
# Persistent caches (delete a directory to reset it):
#   ~/.cache/act        action repos, fetched once (--action-offline-mode never re-fetches them)
#   ~/.cache/actcache   act's actions/cache server: npm cache, buildx gha layer cache
#   act-toolcache       docker volume act mounts at /opt/hostedtoolcache: Node, GitVersion
#   $CI_STEPS_CACHE     Trivy DB, tool binaries, .NET SDK (default ~/.cache/ci-steps)
# Env: ACT (act binary, default act), ACT_IMAGE (runner image).
set -euo pipefail
cd "$(dirname "$0")/.."
ACT=${ACT:-act}
IMAGE=${ACT_IMAGE:-ghcr.io/catthehacker/ubuntu:act-24.04}
WF=.github/workflows/self-test.yml
cache=${CI_STEPS_CACHE:-$HOME/.cache/ci-steps}
actions=$HOME/.cache/act
mkdir -p "$cache/dotnet" "$cache/logs"
docker image inspect "$IMAGE" >/dev/null 2>&1 || docker pull "$IMAGE"

# act clones a repo once per sub-action path. codeql-action is ~800 MB and used as init, analyze and
# upload-sarif, so copy one finished clone to the other two paths instead of cloning it three times.
# ponytail: hard-coded to codeql-action; generalise if another large multi-action repo shows up.
sha=$(grep -rhoE 'github/codeql-action/[a-z-]+@[0-9a-f]{40}' --include='*.yml' . | head -1 | sed 's/.*@//')
src=$(find "$actions" -maxdepth 1 -name "github-codeql-action-*@$sha" 2>/dev/null | head -1)
if [[ -n $src ]]; then
  for p in init analyze upload-sarif; do
    [[ -e $actions/github-codeql-action-$p@$sha ]] || cp -a "$src" "$actions/github-codeql-action-$p@$sha"
  done
fi

# The golden-path workflows call this repo's actions as your-org/ci-steps/<path>@v1. act's --local-repository would
# switch it to in-memory clones of every action (codeql-action alone exhausts RAM), so instead: snapshot the working
# tree into a throwaway git repo tagged v1, and point act's offline cache entry for each such action at it.
self=$cache/self-snapshot
rm -rf "$self" && mkdir -p "$self"
while IFS= read -r -d '' f; do
  if [[ -e $f ]]; then cp --parents -- "$f" "$self"; fi  # skips files deleted but not yet staged
done < <(git ls-files -z --cached --others --exclude-standard)
git -C "$self" init -q && git -C "$self" add -A
git -C "$self" -c user.name=act -c user.email=act@localhost commit -qm snapshot && git -C "$self" tag v1
while IFS= read -r path; do
  ln -sfn "$self" "$actions/your-org-ci-steps-${path//\//-}@v1"
done < <(grep -rhoE 'your-org/ci-steps/[a-z/-]+@v1' .github/workflows | sed -E 's#your-org/ci-steps/(.*)@v1#\1#' | sort -u)

act_args=(push -W "$WF" --bind --pull=false --action-offline-mode -P "ubuntu-latest=$IMAGE"
  --artifact-server-path "$cache/artifacts"
  --container-options "-v $cache:$cache"
  --env "CI_STEPS_CACHE=$cache" --env "DOTNET_INSTALL_DIR=$cache/dotnet")

jobs=("$@")
[[ ${#jobs[@]} -gt 0 ]] || mapfile -t jobs < <(yq -r '.jobs | keys | .[]' "$WF")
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
for job in "${jobs[@]}"; do
  # Matrix legs run one at a time: under act they share the host network (and ports).
  mapfile -t legs < <(yq -r ".jobs.\"$job\".strategy.matrix.include[]? | to_entries | .[0] | .key + \":\" + .value" "$WF")
  [[ ${#legs[@]} -gt 0 ]] || legs=('')
  for leg in "${legs[@]}"; do
    name=$job${leg:+-${leg#*:}}
    log=$cache/logs/$name.log
    dirty=$(git diff --name-only -- test/fixtures)
    if "$ACT" "${act_args[@]}" -j "$job" ${leg:+--matrix "$leg"} >"$log" 2>&1; then
      echo "ok    $name"
    else
      echo "FAIL  $name  (log: $log)"
      failed=1
    fi
    tidy_fixtures "$dirty"
  done
done
exit $failed
