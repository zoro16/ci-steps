#!/usr/bin/env bash
# Breaking changes since the last release (README "Conventions": breaking one means a new major version). Compares the
# public surface of every action.yml and reusable workflow (on: workflow_call) with the newest vX.Y.Z tag reachable
# from HEAD. Fails on a removed action or workflow, a removed input, output or secret, an input or secret that is now
# required (or new and required), and a workflow input whose type changed. A commit since that tag whose message says
# "+semver: major" (GitVersion's major bump) declares the break on purpose and skips the check.
#   test/compat.sh            # against the newest release tag
#   test/compat.sh v1.2.0     # against a given ref
# Env: YQ_BIN (a local mikefarah yq v4; default: the pinned container image).
set -euo pipefail
cd "$(dirname "$0")/.."
YQ=mikefarah/yq:4.55.1@sha256:fa87b3ad7c976c0bed64906caf15d7038da29b47d70259a613aa7694de6dc71b

# surface DIR: one JSON object {file: surface} for the actions and reusable workflows under DIR.
surface() {
  local dir=$1 files=() f
  while IFS= read -r f; do files+=("$f"); done < <(cd "$dir" && { find . -name action.yml -not -path './.git/*' -not -path './test/*' \
    -not -path './examples/*' -not -path './.ci-steps-fixtures/*'; ls .github/workflows/*.yml 2>/dev/null; } | sed 's|^\./||' | sort)
  local q='[{"file": filename, "doc": .}]'
  { if [[ -n ${YQ_BIN:-} ]]; then (cd "$dir" && "$YQ_BIN" ea -o=json -I0 "$q" "${files[@]}")
    else docker run --rm -i -v "$(cd "$dir" && pwd):/w:ro" -w /w "$YQ" ea -o=json -I0 "$q" "${files[@]}"; fi; } | jq -c '
    map(.file as $f | .doc as $d
      | if ($d.runs | type) == "object" then
          {($f): {inputs: (($d.inputs // {}) | map_values({required: (.required // false), type: "string"})),
                  secrets: {}, outputs: (($d.outputs // {}) | keys)}}
        elif ($d.on | type) == "object" and ($d.on | has("workflow_call")) then
          ($d.on.workflow_call // {}) as $c
          | {($f): {inputs: (($c.inputs // {}) | map_values({required: (.required // false), type: (.type // "string")})),
                    secrets: (($c.secrets // {}) | map_values({required: (.required // false)})),
                    outputs: (($c.outputs // {}) | keys)}}
        else {} end) | add // {}'
}

[[ $(git rev-parse --is-shallow-repository) == false ]] || { echo "✗ shallow clone: check out with fetch-depth 0 so the release tags are there"; exit 1; }
base=${1:-$(git tag -l 'v[0-9]*.[0-9]*.[0-9]*' --merged HEAD --sort=-v:refname | head -1)}
if [[ -z $base ]]; then echo "no release tag reachable from HEAD: nothing to be compatible with"; exit 0; fi
if grep -qiE '\+semver:[[:space:]]*(major|breaking)' <<<"$(git log --format=%B "$base..HEAD")"; then
  echo "a commit since $base declares a major version (+semver: major): breaking changes are allowed"; exit 0
fi

# In the checkout, not in /tmp: under act this runs in a container, and the yq container mounts the host's directories.
mkdir -p .ci-steps-fixtures && old=$(mktemp -d "$PWD/.ci-steps-fixtures/compat.XXXXXX"); trap 'rm -rf "$old"' EXIT
chmod 755 "$old"  # mktemp makes it 700, and the yq container runs as another user
git archive "$base" | tar -x -C "$old"
before=$(surface "$old"); after=$(surface .)

# Into a variable first: a jq error inside <( ) would be ignored and the check would pass without checking.
found=$(jq -rn --argjson a "$before" --argjson b "$after" '
  $a | to_entries[] | .key as $f | .value as $o | $b[$f] as $n
  | if $n == null then "\($f): removed"
    else
      ( $o.inputs | to_entries[] | .key as $k | .value as $v | $n.inputs[$k] as $w
        | if $w == null then "\($f): input \($k) removed"
          elif ($w.required and ($v.required | not)) then "\($f): input \($k) is now required"
          elif $w.type != $v.type then "\($f): input \($k) changed type \($v.type) -> \($w.type)"
          else empty end ),
      ( $n.inputs | to_entries[] | .key as $k | select(.value.required and ($o.inputs | has($k) | not))
        | "\($f): new input \($k) is required (give it a default)" ),
      ( $o.secrets | to_entries[] | .key as $k | .value as $v | $n.secrets[$k] as $w
        | if $w == null then "\($f): secret \($k) removed"
          elif ($w.required and ($v.required | not)) then "\($f): secret \($k) is now required"
          else empty end ),
      ( $n.secrets | to_entries[] | .key as $k | select(.value.required and ($o.secrets | has($k) | not))
        | "\($f): new secret \($k) is required" ),
      ( $o.outputs[] as $k | select($n.outputs | index($k) | not) | "\($f): output \($k) removed" )
    end')
problems=(); [[ -z $found ]] || while IFS= read -r p; do problems+=("$p"); done <<<"$found"

for p in ${problems[@]+"${problems[@]}"}; do echo "✗ $p"; done
echo "$(jq 'length' <<<"$before") actions and workflows of $base checked, ${#problems[@]} breaking change(s)"
if (( ${#problems[@]} > 0 )); then
  echo "Callers of v${base#v} would break. Keep the old name (deprecate it in its description) or, for a new major version, say \"+semver: major\" in a commit message."
  exit 1
fi
