#!/usr/bin/env bash
# Enforce the frozen action conventions (README "Conventions"). Run from anywhere; exits non-zero on any violation.
set -euo pipefail
cd "$(dirname "$0")/.."
YQ=mikefarah/yq:4.55.1@sha256:fa87b3ad7c976c0bed64906caf15d7038da29b47d70259a613aa7694de6dc71b
kebab='^[a-z0-9]+(-[a-z0-9]+)*$'
sha_ref='^[A-Za-z0-9_.-]+/[A-Za-z0-9_./-]+@[0-9a-f]{40}$'
n=0
bad() { echo "✗ $1: $2"; n=$((n + 1)); }

mapfile -t files < <(find . -name action.yml -not -path './.git/*' -not -path './test/*' -not -path './.ci-steps-fixtures/*' | sed 's|^\./||' | sort)
# One yq run converts every action.yml to JSON: [{"file": ..., "doc": ...}, ...]
json=$(docker run --rm -i -v "$PWD:/w:ro" -w /w "$YQ" ea -o=json -I0 '[{"file": filename, "doc": .}]' "${files[@]}")

while IFS= read -r a; do
  file=$(jq -r .file <<<"$a"); dir=${file%/action.yml}; doc=$(jq -c .doc <<<"$a")
  [[ $(jq -r .name <<<"$doc") == "ci-steps/$dir" ]] || bad "$file" "name must be ci-steps/$dir"
  [[ -n $(jq -r '.description // empty' <<<"$doc") ]] || bad "$file" "missing description"
  [[ $(jq -r .runs.using <<<"$doc") == composite ]] || bad "$file" "must be a composite action"

  while IFS=$'\x1f' read -r name desc required hasdefault; do
    [[ $name =~ $kebab ]] || bad "$file" "input '$name' is not kebab-case"
    [[ -n $desc ]] || bad "$file" "input '$name' has no description"
    if [[ $required == true && $hasdefault == true ]]; then bad "$file" "required input '$name' has a default"; fi
    if [[ $required != true && $hasdefault != true ]]; then bad "$file" "optional input '$name' needs an explicit default"; fi
  done < <(jq -r '(.inputs // {}) | to_entries[] | [.key, (.value.description // ""), (.value.required // false | tostring), (.value | has("default") | tostring)] | map(tostring | gsub("\n"; " ")) | join("\u001f")' <<<"$doc")

  while IFS=$'\x1f' read -r name desc; do
    [[ $name =~ $kebab ]] || bad "$file" "output '$name' is not kebab-case"
    [[ -n $desc ]] || bad "$file" "output '$name' has no description"
  done < <(jq -r '(.outputs // {}) | to_entries[] | [.key, (.value.description // "")] | map(tostring | gsub("\n"; " ")) | join("\u001f")' <<<"$doc")

  while IFS=$'\x1f' read -r i uses shell run; do
    if [[ -n $uses && $uses != ./* && ! $uses =~ $sha_ref ]]; then bad "$file" "step $i: '$uses' must be pinned to a full commit SHA"; fi
    if [[ -n $run ]]; then
      [[ $shell == bash ]] || bad "$file" "step $i: run steps must use shell: bash"
      # Expressions in run: are spliced into the script before it runs (script injection); pass them via env:.
      # shellcheck disable=SC2016 # literal ${{ on purpose
      [[ $run != *'${{'* ]] || bad "$file" "step $i: \${{ }} inside run:, pass it through env:"
    fi
  done < <(jq -r '.runs.steps | to_entries[] | [.key, (.value.uses // ""), (.value.shell // ""), (.value.run // "" | gsub("\n"; " "))] | map(tostring | gsub("\n"; " ")) | join("\u001f")' <<<"$doc")
done < <(jq -c '.[]' <<<"$json")

# Workflows: third-party actions pinned too. The golden-path workflows call this repo's own actions as
# your-org/ci-steps/<path>@v1 (a reusable workflow can't address its own repo any other way).
self_ref='^your-org/ci-steps/(.+)@v1$'
while IFS= read -r line; do
  ref=$(sed -E 's/.*uses:[[:space:]]*([^[:space:]#]+).*/\1/' <<<"$line")
  if [[ $ref =~ $self_ref ]]; then
    [[ ${BASH_REMATCH[1]} == .github/workflows/* || -f ${BASH_REMATCH[1]}/action.yml ]] || bad "${line%%:*}" "'$ref': no such action in this repo"
    continue
  fi
  [[ $ref == ./* || $ref =~ $sha_ref ]] || bad "${line%%:*}" "'$ref' must be pinned to a full commit SHA"
done < <(grep -Hn 'uses:' .github/workflows/*.yml)

# Workflow steps that call this repo's actions (./x or your-org/ci-steps/x@v1) must pass only declared inputs and
# every required one.
wfjson=$(docker run --rm -i -v "$PWD:/w:ro" -w /w "$YQ" ea -o=json -I0 '[{"file": filename, "doc": .}]' .github/workflows/*.yml)
while IFS=$'\x1f' read -r wf job path given; do
  a=$(jq -c --arg f "$path/action.yml" '.[] | select(.file == $f) | .doc' <<<"$json")
  [[ -n $a ]] || continue  # missing actions are reported above
  while IFS= read -r k; do
    [[ -n $k ]] || continue
    jq -e --arg k "$k" '(.inputs // {}) | has($k)' <<<"$a" >/dev/null || bad "$wf" "job $job: $path has no input '$k'"
  done < <(tr ',' '\n' <<<"$given")
  while IFS= read -r k; do
    [[ ,$given, == *",$k,"* ]] || bad "$wf" "job $job: $path needs input '$k'"
  done < <(jq -r '(.inputs // {}) | to_entries[] | select(.value.required == true) | .key' <<<"$a")
done < <(jq -r '.[] | .file as $f | (.doc.jobs // {}) | to_entries[] | .key as $j | (.value.steps // [])[]
  | select(.uses != null) | (try (.uses | capture("^(\\./|your-org/ci-steps/)(?<p>[^@]+)(@v1)?$").p) catch null) as $p | select($p != null)
  | [$f, $j, $p, ((.with // {}) | keys | join(","))] | join("\u001f")' <<<"$wfjson")

echo "${#files[@]} actions checked, $n violation(s)"
(( n == 0 ))
