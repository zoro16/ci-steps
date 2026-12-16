#!/usr/bin/env bash
# Trivy image scan of a local or remote image; SARIF for code scanning plus a severity-gated table.
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/common.sh"
: "${IMAGE:?image is required}"
out=${RUNNER_TEMP:?}/ci-steps-scan-image
cache=${CI_STEPS_CACHE:-$RUNNER_TEMP}/trivy-cache  # set CI_STEPS_CACHE to keep the DB between runs
mkdir -p "$out" "$cache"
args=(image --cache-dir /cache --scanners vuln --severity "$SEVERITY" "$IMAGE")
[[ $IGNORE_UNFIXED == true ]] && args+=(--ignore-unfixed)
# The docker socket lets trivy read images that only exist in the local daemon (build/docker output).
t() { docker run --rm -v /var/run/docker.sock:/var/run/docker.sock -v "$cache:/cache" "$TRIVY_IMAGE" "${args[@]}" "$@"; }
rc=0
t --format sarif --quiet >"$out/trivy-image.sarif" || rc=1
t --format table --exit-code 1 || rc=1
if jq -e '.runs' "$out/trivy-image.sarif" >/dev/null 2>&1; then echo "sarif=$out/trivy-image.sarif" >>"$GITHUB_OUTPUT"; fi
exit $rc
