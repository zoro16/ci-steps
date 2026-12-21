#!/usr/bin/env bash
# Trivy image scan of a local or remote image; SARIF for code scanning plus a severity-gated table.
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/common.sh"
: "${IMAGE:?image is required}"
out=${RUNNER_TEMP:?}/ci-steps-scan-image
cache=${CI_STEPS_CACHE:-$RUNNER_TEMP}/trivy-cache  # set CI_STEPS_CACHE to keep the DB between runs
mkdir -p "$out" "$cache"
args=(image --cache-dir /cache --severity "$SEVERITY" "$IMAGE")
mounts=(-v /var/run/docker.sock:/var/run/docker.sock -v "$cache:/cache")
iu=(); [[ $IGNORE_UNFIXED == true ]] && iu=(--ignore-unfixed)
if [[ -n ${TRIVYIGNORE:-} && -f $TRIVYIGNORE ]]; then
  mounts+=(-v "$(realpath "$TRIVYIGNORE"):/trivyignore:ro") && args+=(--ignorefile /trivyignore)
fi
# Trivy reads the image from the local daemon (build/docker output); pull one that is only in a registry, with the
# daemon's own login (auth/registry), e.g. to rescan a released image.
docker image inspect "$IMAGE" >/dev/null 2>&1 || docker pull -q "$IMAGE" >/dev/null || die "can't pull $IMAGE"
t() { docker run --rm "${mounts[@]}" "$TRIVY_IMAGE" "${args[@]}" "$@"; }
rc=0
t --scanners vuln "${iu[@]}" --format sarif --quiet >"$out/trivy-image.sarif" || rc=1
# --show-suppressed: what .trivyignore hides is listed too, so an ignore never goes unnoticed.
t --scanners vuln "${iu[@]}" --format table --show-suppressed --exit-code 1 || rc=1
if [[ $IGNORE_UNFIXED == true ]]; then
  t --scanners vuln --format json --quiet >"$out/trivy-image-all.json" || true
  trivy_unfixed "$out/trivy-image-all.json" "$IMAGE" "$SEVERITY"
fi
if [[ ${LICENSES:-true} == true ]]; then
  echo "::group::licences (application dependencies)"
  t --scanners license --pkg-types library --format table --exit-code 1 || { rc=1; echo "::error::image licence check failed (see table; allow a licence in $TRIVYIGNORE)"; }
  echo "::endgroup::"
fi
if jq -e '.runs' "$out/trivy-image.sarif" >/dev/null 2>&1; then echo "sarif=$out/trivy-image.sarif" >>"$GITHUB_OUTPUT"; fi
exit $rc
