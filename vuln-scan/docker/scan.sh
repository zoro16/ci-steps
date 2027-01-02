#!/usr/bin/env bash
# Trivy image scan of a local or registry image; SARIF for code scanning plus a severity-gated table.
# A registry image is scanned on every platform of its index (attestation manifests left out): a docker pull would
# only fetch the runner's, and an arm64-only vulnerability would pass. Every platform must pass.
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/common.sh"
: "${IMAGE:?image is required}"
out=${RUNNER_TEMP:?}/ci-steps-scan-image
cache=${CI_STEPS_CACHE:-$RUNNER_TEMP}/trivy-cache  # set CI_STEPS_CACHE to keep the DB between runs
mkdir -p "$out" "$cache"
args=(image --cache-dir /cache --severity "$SEVERITY")
mounts=(-v /var/run/docker.sock:/var/run/docker.sock -v "$cache:/cache")
iu=(); [[ $IGNORE_UNFIXED == true ]] && iu=(--ignore-unfixed)
if [[ -n ${TRIVYIGNORE:-} && -f $TRIVYIGNORE ]]; then
  mounts+=(-v "$(realpath "$TRIVYIGNORE"):/trivyignore:ro") && args+=(--ignorefile /trivyignore)
fi

# Targets: the local image (build/docker output), or each platform of the registry image by its own digest, pulled
# with the daemon's login (auth/registry). Trivy then reads them from the daemon.
# SOURCE=registry never trusts the daemon: it may hold one platform, or an older image under the tag (self-hosted).
[[ ${SOURCE:-auto} =~ ^(auto|registry)$ ]] || die "source must be auto or registry, got '$SOURCE'"
if [[ ${SOURCE:-auto} == auto ]] && docker image inspect "$IMAGE" >/dev/null 2>&1; then
  targets=("$IMAGE")
else
  repo=${IMAGE%@*}
  [[ ${repo##*/} != *:* ]] || repo=${repo%:*}  # drop the tag, not a registry port
  raw=$(docker buildx imagetools inspect --raw "$IMAGE") || die "can't read $IMAGE from the registry"
  targets=(); while IFS= read -r l; do targets+=("$l"); done < <(jq -r --arg r "$repo" --arg i "$IMAGE" '
    if .manifests then .manifests[] | select((.platform.os // "unknown") != "unknown") | "\($r)@\(.digest)" else $i end' <<<"$raw")
  [[ ${#targets[@]} -gt 0 ]] || die "$IMAGE lists no platform images to scan"
  for p in "${targets[@]}"; do docker pull -q "$p" >/dev/null || die "can't pull $p"; done
  [[ ${#targets[@]} == 1 ]] || echo "scanning ${#targets[@]} platforms of $IMAGE"
fi

t() { docker run --rm "${mounts[@]}" "$TRIVY_IMAGE" "${args[@]}" "$@"; }
rc=0
# ponytail: SARIF for the first platform only (one code-scanning category); the gate covers them all.
t --scanners vuln ${iu[@]+"${iu[@]}"} --format sarif --quiet "${targets[0]}" >"$out/trivy-image.sarif" || rc=1
for target in "${targets[@]}"; do
  [[ ${#targets[@]} == 1 ]] || echo "::group::$target"
  # --show-suppressed: what .trivyignore hides is listed too, so an ignore never goes unnoticed.
  t --scanners vuln ${iu[@]+"${iu[@]}"} --format table --show-suppressed --exit-code 1 "$target" || { rc=1; echo "::error::$target: vulnerabilities at $SEVERITY"; }
  if [[ $IGNORE_UNFIXED == true ]]; then
    t --scanners vuln --format json --quiet "$target" >"$out/trivy-image-all.json" || true
    trivy_unfixed "$out/trivy-image-all.json" "$target" "$SEVERITY"
  fi
  if [[ ${LICENSES:-true} == true ]]; then
    echo "licences (application dependencies):"
    t --scanners license --pkg-types library --format table --exit-code 1 "$target" \
      || { rc=1; echo "::error::$target: licence check failed (see table; allow a licence in $TRIVYIGNORE)"; }
    if [[ " ${args[*]} " == *' --ignorefile '* ]]; then  # the table names the vulnerabilities it hides, not the licences
      t --scanners license --pkg-types library --format json --show-suppressed --quiet "$target" >"$out/trivy-image-ignored.json" || true
      trivy_suppressed "$out/trivy-image-ignored.json" "$target"
    fi
  fi
  [[ ${#targets[@]} == 1 ]] || echo "::endgroup::"
done
[[ $IGNORE_UNFIXED != true ]] || echo "unfixed=$UNFIXED" >>"$GITHUB_OUTPUT"
if jq -e '.runs' "$out/trivy-image.sarif" >/dev/null 2>&1; then echo "sarif=$out/trivy-image.sarif" >>"$GITHUB_OUTPUT"
else rc=1; echo "::error::Trivy left no report of $IMAGE: nothing shows that it scanned anything"; fi
exit $rc
