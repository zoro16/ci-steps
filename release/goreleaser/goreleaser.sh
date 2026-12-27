#!/usr/bin/env bash
# GoReleaser (lib/tools.txt) with ARGS, in the working directory, as goreleaser/goreleaser-action ran it; outputs
# artifacts and metadata from the dist dir (the config's dist:, default dist).
# Env: GORELEASER_VERSION, ARGS, GITHUB_TOKEN.
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/common.sh"

GORELEASER_VERSION=$(tool_resolve goreleaser "${GORELEASER_VERSION:-$(tool_version goreleaser)}") || exit 1
[[ $GORELEASER_VERSION =~ ^v[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.]+)?$ ]] \
  || die "goreleaser-version must be a version such as $(tool_version goreleaser) (or a range: '~> v2', latest), got '$GORELEASER_VERSION'"
[[ -n ${ARGS//[[:space:]]/} ]] || die "args is empty"
# Split as a shell would split words, quotes and backslashes included, without expanding anything.
split=$(printf '%s' "$ARGS" | xargs printf '%s\n') || die "args does not parse (an unmatched quote?): $ARGS"
args=()
read_lines args <<<"$split"

config=''
for ((i = 0; i < ${#args[@]}; i++)); do
  case ${args[i]} in
    --config=*) config=${args[i]#--config=} ;;
    --config) config=${args[i + 1]:-} ;;
  esac
done
if [[ -z $config ]]; then
  for f in .config/goreleaser.yaml .config/goreleaser.yml .goreleaser.yaml .goreleaser.yml goreleaser.yaml goreleaser.yml; do
    if [[ -f $f ]]; then config=$f; fi  # the last one found, as goreleaser-action picked it
  done
fi

tool_fetch goreleaser "$GORELEASER_VERSION"
"$TOOL_BIN" "${args[@]}"

dist=dist
if [[ -n $config && -f $config ]]; then
  d=$(sed -nE "s/^dist:[[:space:]]*['\"]?([^'\"#]*[^'\"#[:space:]])['\"]?[[:space:]]*(#.*)?$/\1/p" "$config" | tail -1)
  dist=${d:-dist}
fi
for name in artifacts metadata; do
  f=$dist/$name.json
  [[ -f $f ]] || continue
  [[ $(tr -d '[:space:]' <"$f") != null ]] || continue
  delim="ci_steps_$(head -c 16 /dev/urandom | od -An -tx1 | tr -d ' \n')"
  printf '%s<<%s\n%s\n%s\n' "$name" "$delim" "$(cat "$f")" "$delim" >>"${GITHUB_OUTPUT:?}"
done
