#!/usr/bin/env bash
# Enforce the frozen action conventions (README "Conventions"). Run from anywhere; exits non-zero on any violation.
# Env: YQ_BIN (a local mikefarah yq v4; default: the pinned container image).
set -euo pipefail
cd "$(dirname "$0")/.."
YQ=mikefarah/yq:4.55.1@sha256:fa87b3ad7c976c0bed64906caf15d7038da29b47d70259a613aa7694de6dc71b
kebab='^[a-z0-9]+(-[a-z0-9]+)*$'
sha_ref='^[A-Za-z0-9_.-]+/[A-Za-z0-9_./-]+@[0-9a-f]{40}$'
n=0
# yq_json FILE...: [{"file": ..., "doc": ...}] for YAML files. YQ_BIN = a local mikefarah yq v4 instead of the image.
yq_json() {
  local q='[{"file": filename, "doc": .}]'
  if [[ -n ${YQ_BIN:-} ]]; then "$YQ_BIN" ea -o=json -I0 "$q" "$@"
  else docker run --rm -i -v "$PWD:/w:ro" -w /w "$YQ" ea -o=json -I0 "$q" "$@"; fi
}
bad() { echo "✗ $1: $2"; n=$((n + 1)); }

files=(); while IFS= read -r f; do files+=("$f"); done < <(find . -name action.yml -not -path './.git/*' -not -path './test/*' -not -path './.ci-steps-fixtures/*' | sed 's|^\./||' | sort)
# One yq run converts every action.yml to JSON: [{"file": ..., "doc": ...}, ...]
json=$(yq_json "${files[@]}")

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

# Workflows: third-party actions pinned too. The standard pipelines call this repo's own actions as
# zoro16/ci-steps/<path>@v1 (a reusable workflow can't address its own repo any other way).
self_ref='^zoro16/ci-steps/(.+)@v1$'
# Forgejo workflows may name an action by URL (actions that exist only on a Forgejo instance), pinned the same way.
url_sha_ref='^https://[A-Za-z0-9.-]+/[A-Za-z0-9_.-]+/[A-Za-z0-9_./-]+@[0-9a-f]{40}$'
# This repo's workflows, the act-only ones under test/workflows and the callers under examples/.
workflows=(); while IFS= read -r f; do workflows+=("$f"); done < <(ls .github/workflows/*.yml test/workflows/*.yml; find examples -name '*.yml' -not -name GitVersion.yml -not -name infracost.yml | sort)
while IFS= read -r line; do
  ref=$(sed -E 's/.*uses:[[:space:]]*([^[:space:]#]+).*/\1/' <<<"$line")
  if [[ $ref =~ $self_ref ]]; then
    [[ ${BASH_REMATCH[1]} == .github/workflows/* || -f ${BASH_REMATCH[1]}/action.yml ]] || bad "${line%%:*}" "'$ref': no such action in this repo"
    continue
  fi
  [[ ${line%%:*} == examples/forgejo/* && $ref =~ $url_sha_ref ]] && continue
  [[ $ref == ./* || $ref =~ $sha_ref ]] || bad "${line%%:*}" "'$ref' must be pinned to a full commit SHA"
done < <(grep -Hn 'uses:' "${workflows[@]}")

# Workflow steps that call this repo's actions (./x or zoro16/ci-steps/x@v1) must pass only declared inputs and
# every required one.
wfjson=$(yq_json "${workflows[@]}")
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
  | select(.uses != null) | (try (.uses | capture("^(\\./|zoro16/ci-steps/)(?<p>[^@]+)(@v1)?$").p) catch null) as $p | select($p != null)
  | [$f, $j, $p, ((.with // {}) | keys | join(","))] | join("\u001f")' <<<"$wfjson")

# Jobs that call this repo's reusable workflows (./.github/workflows/x.yml or zoro16/ci-steps/.github/workflows/x.yml@v1):
# the workflow exists, every input and secret passed is declared, and every required one is passed.
calls=0
while IFS=$'\x1f' read -r wf job path given secrets; do
  calls=$((calls + 1))
  w=$(jq -c --arg f "$path" '.[] | select(.file == $f) | .doc.on.workflow_call // empty' <<<"$wfjson")
  [[ -n $w ]] || { bad "$wf" "job $job: $path is not a reusable workflow in this repo"; continue; }
  for kind in inputs secrets; do
    have=$given; [[ $kind == secrets ]] && have=$secrets
    [[ $have == '*' ]] && continue  # secrets: inherit
    while IFS= read -r k; do
      [[ -n $k ]] || continue
      jq -e --arg k "$k" --arg t "$kind" '(.[$t] // {}) | has($k)' <<<"$w" >/dev/null || bad "$wf" "job $job: $path has no $kind '$k'"
    done < <(tr ',' '\n' <<<"$have")
    while IFS= read -r k; do
      [[ ,$have, == *",$k,"* ]] || bad "$wf" "job $job: $path needs $kind '$k'"
    done < <(jq -r --arg t "$kind" '(.[$t] // {}) | to_entries[] | select(.value.required == true) | .key' <<<"$w")
  done
done < <(jq -r '.[] | .file as $f | (.doc.jobs // {}) | to_entries[] | .key as $j | select(.value.uses != null)
  | (try (.value.uses | capture("^(\\./|zoro16/ci-steps/)(?<p>\\.github/workflows/[^@]+)(@v1)?$").p) catch null) as $p
  | select($p != null)
  | [$f, $j, $p, ((.value.with // {}) | keys | join(",")),
     (if (.value.secrets | type) == "object" then (.value.secrets | keys | join(",")) else "*" end)] | join("\u001f")' <<<"$wfjson")

# GitHub resolves a reusable workflow's nested calls while parsing the caller, whether or not the job would run. Until
# a v1 tag exists, a triggered workflow here that calls (through ./) one calling zoro16/ci-steps/.github/workflows/*@v1
# is rejected as invalid; those runs belong in test/workflows (act only).
while IFS=$'\x1f' read -r wf job path; do
  bad "$wf" "job $job: $path calls zoro16/ci-steps/.github/workflows/*@v1, which GitHub resolves at parse time; move the job to test/workflows"
done < <(jq -r '(map(select(.doc.jobs != null and ([.doc.jobs[] | .uses // empty | select(test("^zoro16/ci-steps/\\.github/workflows/"))] | length > 0)) | .file)) as $nested
  | .[] | select(.file | startswith(".github/workflows/")) | select((.doc.on | type == "object" and has("workflow_call")) | not) | .file as $f
  | (.doc.jobs // {}) | to_entries[] | select(.value.uses != null) | (.value.uses | ltrimstr("./")) as $p | select($nested | index($p))
  | [$f, .key, $p] | join("\u001f")' <<<"$wfjson")

# vuln-scan/common looks for secrets in the git history: in a shallow checkout it sees one commit and passes.
while IFS=$'\x1f' read -r wf job; do
  bad "$wf" "job $job: vuln-scan/common needs actions/checkout with fetch-depth: 0 (or history: 'false')"
done < <(jq -r '.[] | .file as $f | (.doc.jobs // {}) | to_entries[] | .key as $j | (.value.steps // []) as $s
  | select(any($s[]; (.uses // "" | test("^(\\./|zoro16/ci-steps/)vuln-scan/common(@|$)")) and ((.with.history // true | tostring) != "false")))
  | select(any($s[]; (.uses // "" | startswith("actions/checkout@")) and (.with["fetch-depth"] | tostring) == "0") | not)
  | [$f, $j] | join("\u001f")' <<<"$wfjson")

# Actions run their scripts as commands ("$GITHUB_ACTION_PATH/login.sh"): a shell script must be executable in git.
shell_re='^#!.*(/|env +)(ba)?sh( |$)'
while IFS= read -r f; do
  if [[ -f $f ]] && IFS= read -r first <"$f" && [[ $first =~ $shell_re ]]; then
    bad "$f" "a shell script that isn't executable in git (git update-index --chmod=+x $f)"
  fi
done < <(git ls-files -s | awk '$1 == "100644" { print $4 }')

echo "${#files[@]} actions and $calls workflow calls checked, $n violation(s)"
(( n == 0 ))
