#!/usr/bin/env bash
# What setup/rust caches, for actions/cache: the target dir, and cargo's registry and git checkouts. The key: OS, arch,
# job, workspace, compiler (rustc -vV) and build settings (CARGO_*/RUST* variables), the month, then the manifests,
# lockfile, toolchain file and cargo config. A dependency change starts from the latest cache of the same month. A new
# month starts cold, so artifacts of old dependencies stop piling up in target (a composite action has no post step
# to clean target before actions/cache saves it, as Swatinem/rust-cache did). Run in the working directory.
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/common.sh"

hash() { sha256_of | cut -c1-20; }

meta=$(cargo metadata --no-deps --offline --format-version 1 2>/dev/null) \
  || { echo "::notice::no Cargo workspace in $(pwd): nothing to cache"; exit 0; }
root=$(jq -r .workspace_root <<<"$meta")
target=$(jq -r .target_directory <<<"$meta")
# Incremental artifacts are kept per source file: useless to the next commit, and the bulk of a cached target.
if [[ -z ${CARGO_INCREMENTAL:-} ]]; then export CARGO_INCREMENTAL=0; echo CARGO_INCREMENTAL=0 >>"$GITHUB_ENV"; fi

settings=$(env | grep -E '^(CARGO|RUST)[A-Z0-9_]*=' \
  | grep -vE '^(CARGO_HOME|RUSTUP_HOME|CARGO_TERM_[A-Z_]+|CARGO_REGISTRY_TOKEN|CARGO_REGISTRIES_[A-Z0-9_]+_TOKEN)=' | LC_ALL=C sort || true)
compiler=$(printf '%s\n%s\n' "$(rustc -vV)" "$settings" | hash)
inputs=$({
  find "$root" \( -path "$target" -o -name .git \) -prune -o \( -name Cargo.toml -o -name Cargo.lock \) -type f -print
  for f in rust-toolchain rust-toolchain.toml .cargo/config.toml .cargo/config; do [[ ! -f $root/$f ]] || echo "$root/$f"; done
} | LC_ALL=C sort | while IFS= read -r f; do printf '%s %s\n' "${f#"$root"/}" "$(hash <"$f")"; done | hash)
ws=$(printf '%s' "${root#"${GITHUB_WORKSPACE:-}"}" | hash | cut -c1-8)
prefix="ci-steps-rust-v1-${RUNNER_OS:-$(uname -s)}-$(arch)-${GITHUB_JOB:-job}-$ws-$compiler-$(date -u +%Y%m)-"

paths=$target
cargo_home=${CARGO_HOME:-$HOME/.cargo}
# A CARGO_HOME under CI_STEPS_CACHE (self-hosted) persists anyway.
if [[ -z ${CI_STEPS_CACHE:-} || $cargo_home != "$CI_STEPS_CACHE"/* ]]; then
  paths=$(printf '%s\n' "$target" "$cargo_home/registry/index" "$cargo_home/registry/cache" "$cargo_home/git/db")
fi
delim="ci_steps_$(head -c 16 /dev/urandom | od -An -tx1 | tr -d ' \n')"
{
  echo "key=$prefix$inputs"
  echo "restore-key=$prefix"
  printf 'paths<<%s\n%s\n%s\n' "$delim" "$paths" "$delim"
} >>"$GITHUB_OUTPUT"
echo "Cache key $prefix$inputs"
