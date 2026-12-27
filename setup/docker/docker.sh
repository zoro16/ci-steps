#!/usr/bin/env bash
# Docker Buildx with this job's own docker-container builder on a pinned BuildKit, and QEMU from a pinned binfmt
# image for PLATFORMS: what docker/setup-buildx-action and setup-qemu-action did with their defaults, without their
# unpinned images. A composite action has no post step to remove the builder at the end of the job: a run removes
# the ci-steps builders more than a day old instead (on hosted runners there are none).
# Env: PLATFORMS, DRIVER_OPTS (one per line), BUILDKITD_CONFIG_INLINE.
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/common.sh"

command -v docker >/dev/null || die "docker is not installed on this runner"
docker info >/dev/null 2>&1 || die "no Docker daemon answers (docker info failed)"

if [[ -n ${PLATFORMS:-} ]]; then
  [[ $PLATFORMS =~ ^[a-z0-9/,._-]+$ ]] || die "platforms must be a comma-separated list such as linux/arm64, got '$PLATFORMS'"
  docker run --rm --privileged "$BINFMT_IMAGE" --install "$PLATFORMS" >/dev/null || die "could not install QEMU for $PLATFORMS"
  echo "QEMU emulates: $(docker run --rm --privileged "$BINFMT_IMAGE" | jq -r '.supported | join(", ")')"
fi

# Buildx: the runner's, else the pinned one, as a docker CLI plugin.
if ! docker buildx version >/dev/null 2>&1; then
  tool_fetch buildx
  plugins=${DOCKER_CONFIG:-$HOME/.docker}/cli-plugins
  mkdir -p "$plugins" && cp "$TOOL_BIN" "$plugins/docker-buildx.tmp" && mv -f "$plugins/docker-buildx.tmp" "$plugins/docker-buildx"
fi
docker buildx version

now=$(date +%s)
docker buildx ls --format '{{.Name}}' 2>/dev/null | while IFS= read -r b; do
  if [[ $b =~ ^ci-steps-([0-9]+)- ]] && ((BASH_REMATCH[1] < now - 86400)); then
    docker buildx rm "$b" >/dev/null 2>&1 && echo "removed builder $b, left by a run a day ago"
  fi
done || true

name="ci-steps-$now-${GITHUB_RUN_ID:-local}-$RANDOM"
args=(create --name "$name" --driver docker-container
  --buildkitd-flags '--allow-insecure-entitlement security.insecure --allow-insecure-entitlement network.host')
image=false
while IFS= read -r o; do
  [[ -n ${o//[[:space:]]/} ]] || continue
  args+=(--driver-opt "$o")
  [[ $o != image=* ]] || image=true
done <<<"${DRIVER_OPTS:-}"
[[ $image == true ]] || args+=(--driver-opt "image=$BUILDKIT_IMAGE")
if [[ -n ${BUILDKITD_CONFIG_INLINE:-} ]]; then
  cfg="$(state_dir)/buildkitd-$name.toml"
  printf '%s\n' "$BUILDKITD_CONFIG_INLINE" >"$cfg"
  args+=(--config "$cfg")
fi
docker buildx "${args[@]}" --use >/dev/null
docker buildx inspect --bootstrap --builder "$name" >/dev/null || die "builder $name did not start"
# Later steps use this builder, even if another job on the same Docker host switches the current one.
echo "BUILDX_BUILDER=$name" >>"${GITHUB_ENV:?}"
echo "Builder $name ready ($([[ $image == true ]] && echo "the image in driver-opts" || echo "$BUILDKIT_IMAGE"))"
