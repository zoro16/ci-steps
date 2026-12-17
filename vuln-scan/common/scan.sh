#!/usr/bin/env bash
# Trivy (dependency vulns + IaC misconfig) and gitleaks (secrets) via pinned container images.
# Both always run; exit non-zero if either finds something at/above the gate.
# Reports stream over stdout (no output bind mount), so this also works on docker-in-docker runners.
# ponytail: needs docker, so Linux runners only; add native binaries if macOS/Windows runners need this.
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/common.sh"

src=$(realpath "${SCAN_PATH:-.}")
out=${RUNNER_TEMP:?}/ci-steps-scan
cache=${CI_STEPS_CACHE:-$RUNNER_TEMP}/trivy-cache  # set CI_STEPS_CACHE to keep the DB between runs
mkdir -p "$out" "$cache"
# Mounted at its real path and scanned as "." so SARIF paths are relative to it (code scanning maps them to repo files).
# ponytail: Trivy paths are relative to working-directory, so its SARIF locations are off for a subdir (gitleaks'
# history paths are repo-relative); prefix them if that matters.
run() { docker run --rm --user "$(id -u):$(id -g)" -v "$src:$src:ro" -w "$src" "$@"; }
rc=0

echo "::group::trivy ($SCANNERS, severity $SEVERITY)"
# Installed dependencies (bundler's vendor/bundle, node_modules) carry their own lockfiles; the project's lockfile
# already covers them, and scanning theirs reports the gems' development dependencies as if they were the project's.
trivy_args=(fs . --cache-dir /cache --scanners "$SCANNERS" --severity "$SEVERITY"
  --skip-dirs .git --skip-dirs '**/vendor/bundle' --skip-dirs '**/node_modules')
[[ $IGNORE_UNFIXED == true ]] && trivy_args+=(--ignore-unfixed)
run -v "$cache:/cache" "$TRIVY_IMAGE" "${trivy_args[@]}" --format sarif --quiet >"$out/trivy.sarif" || rc=1
run -v "$cache:/cache" "$TRIVY_IMAGE" "${trivy_args[@]}" --format table --exit-code 1 || rc=1
echo "::endgroup::"

echo "::group::gitleaks ($([[ $HISTORY == true ]] && echo 'git history' || echo 'working tree'))"
gl=(--redact --no-banner --exit-code 1 --report-format sarif --report-path -)
if [[ $HISTORY == true ]]; then
  # History lives at the repo root: mount that (a subdirectory alone is not a git repo, and gitleaks would then scan
  # zero commits and report no leaks) and limit the log to the subdirectory.
  top=$(git -C "$src" rev-parse --show-toplevel 2>/dev/null) || die "history: true needs a git checkout at $src (or set history: false)"
  [[ $(git -C "$top" rev-parse --is-shallow-repository) == true ]] \
    && echo "::warning::shallow clone: gitleaks only sees fetched commits; use fetch-depth 0 for full history"
  rel=$(realpath --relative-to="$top" "$src")
  [[ $rel == . ]] || gl+=(--log-opts "-- $rel")
  docker run --rm --user "$(id -u):$(id -g)" -v "$top:$top:ro" -w "$top" \
    -e GIT_CONFIG_COUNT=1 -e GIT_CONFIG_KEY_0=safe.directory -e GIT_CONFIG_VALUE_0="$top" \
    "$GITLEAKS_IMAGE" git . "${gl[@]}" >"$out/gitleaks.sarif" || rc=1
else
  run "$GITLEAKS_IMAGE" dir . "${gl[@]}" >"$out/gitleaks.sarif" || rc=1
fi
# One annotation per finding (secret values are redacted).
jq -r '.runs[].results[] | .locations[0].physicalLocation as $l
  | "::error file=\($l.artifactLocation.uri),line=\($l.region.startLine)::gitleaks \(.ruleId) in \($l.artifactLocation.uri):\($l.region.startLine)"' \
  "$out/gitleaks.sarif" 2>/dev/null || true
echo "::endgroup::"

for f in trivy gitleaks; do
  if jq -e '.runs' "$out/$f.sarif" >/dev/null 2>&1; then echo "$f-sarif=$out/$f.sarif" >>"$GITHUB_OUTPUT"; fi
done
[[ $rc == 0 ]] || echo "::error::vulnerability scan found issues (see trivy/gitleaks output above)"
exit $rc
