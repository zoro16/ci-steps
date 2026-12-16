#!/usr/bin/env bash
# Trivy (dependency vulns + IaC misconfig) and gitleaks (secrets) via pinned container images.
# Both always run; exit non-zero if either finds something at/above the gate.
# ponytail: needs docker, so Linux runners only; add native binaries if macOS/Windows runners need this.
set -euo pipefail

TRIVY=aquasec/trivy:0.77.0@sha256:6c905f47039ccead7e05e9c452b9a880e02d5a410d7eb6b70fa71fd9f7f54a36
GITLEAKS=ghcr.io/gitleaks/gitleaks:v8.30.1@sha256:c00b6bd0aeb3071cbcb79009cb16a60dd9e0a7c60e2be9ab65d25e6bc8abbb7f

src=$(realpath "${SCAN_PATH:-.}")
out=${RUNNER_TEMP:?}/ci-steps-scan
cache=$RUNNER_TEMP/trivy-cache
mkdir -p "$out" "$cache"
# Mounted at its real path and scanned as "." so SARIF paths are relative to it (code scanning maps them to repo files).
# ponytail: paths are relative to `path`, so SARIF locations are off when path is a subdir; prefix them if that matters.
run() { docker run --rm --user "$(id -u):$(id -g)" -v "$src:$src:ro" -w "$src" -v "$out:/out" "$@"; }
rc=0

echo "::group::trivy ($SCANNERS, severity $SEVERITY)"
trivy_args=(fs . --cache-dir /cache --scanners "$SCANNERS" --severity "$SEVERITY" --skip-dirs .git)
[[ $IGNORE_UNFIXED == true ]] && trivy_args+=(--ignore-unfixed)
run -v "$cache:/cache" "$TRIVY" "${trivy_args[@]}" --format sarif --output /out/trivy.sarif --quiet || rc=1
run -v "$cache:/cache" "$TRIVY" "${trivy_args[@]}" --format table --exit-code 1 || rc=1
echo "::endgroup::"

echo "::group::gitleaks ($([[ $HISTORY == true ]] && echo 'git history' || echo 'working tree'))"
mode=dir
if [[ $HISTORY == true ]]; then
  mode=git
  [[ $(git -C "$src" rev-parse --is-shallow-repository 2>/dev/null) == true ]] \
    && echo "::warning::shallow clone: gitleaks only sees fetched commits; use fetch-depth 0 for full history"
fi
run "$GITLEAKS" "$mode" . --redact --verbose --no-banner --exit-code 1 \
  --report-format sarif --report-path /out/gitleaks.sarif || rc=1
echo "::endgroup::"

for f in trivy gitleaks; do
  if [[ -s $out/$f.sarif ]]; then echo "$f-sarif=$out/$f.sarif" >>"$GITHUB_OUTPUT"; fi
done
[[ $rc == 0 ]] || echo "::error::vulnerability scan found issues (see trivy/gitleaks output above)"
exit $rc
