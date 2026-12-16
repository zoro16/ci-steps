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
# ponytail: paths are relative to `path`, so SARIF locations are off when path is a subdir; prefix them if that matters.
run() { docker run --rm --user "$(id -u):$(id -g)" -v "$src:$src:ro" -w "$src" "$@"; }
rc=0

echo "::group::trivy ($SCANNERS, severity $SEVERITY)"
trivy_args=(fs . --cache-dir /cache --scanners "$SCANNERS" --severity "$SEVERITY" --skip-dirs .git)
[[ $IGNORE_UNFIXED == true ]] && trivy_args+=(--ignore-unfixed)
run -v "$cache:/cache" "$TRIVY_IMAGE" "${trivy_args[@]}" --format sarif --quiet >"$out/trivy.sarif" || rc=1
run -v "$cache:/cache" "$TRIVY_IMAGE" "${trivy_args[@]}" --format table --exit-code 1 || rc=1
echo "::endgroup::"

echo "::group::gitleaks ($([[ $HISTORY == true ]] && echo 'git history' || echo 'working tree'))"
mode=dir
if [[ $HISTORY == true ]]; then
  mode=git
  [[ $(git -C "$src" rev-parse --is-shallow-repository 2>/dev/null) == true ]] \
    && echo "::warning::shallow clone: gitleaks only sees fetched commits; use fetch-depth 0 for full history"
fi
run "$GITLEAKS_IMAGE" "$mode" . --redact --no-banner --exit-code 1 --report-format sarif --report-path - >"$out/gitleaks.sarif" || rc=1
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
