#!/usr/bin/env bash
# For release/crate's steps: the registry that INDEX (the registry-index input) is the index of.
# crate_registry CRATE: export its index, and set REGISTRY_NAME and REGISTRY_KEY (CARGO_REGISTRIES_<NAME>). Nothing without INDEX.
crate_registry() {
  [[ -n ${INDEX:-} ]] || return 0
  [[ $INDEX =~ ^(sparse\+)?https:// ]] || die "registry-index must be an https:// or sparse+https:// URL, not '$INDEX'"
  # cargo refuses a registry that package.publish doesn't name, so it gets that name.
  REGISTRY_NAME=$(cargo metadata --no-deps --format-version 1 | jq -r --arg n "$1" '[.packages[] | select(.name == $n) | .publish // []] | .[0] // []
    | if . == [] or index("ci-steps") then "ci-steps" else join(" ") end')
  [[ $REGISTRY_NAME =~ ^[A-Za-z0-9_-]+$ ]] || die "package.publish of $1 names several registries ($REGISTRY_NAME): registry-index can't tell which of them it is. Name one, or add ci-steps."
  # shellcheck disable=SC2034 # for the caller
  REGISTRY_KEY=CARGO_REGISTRIES_$(tr 'a-z-' 'A-Z_' <<<"$REGISTRY_NAME")
  export "${REGISTRY_KEY}_INDEX=$INDEX"
}
