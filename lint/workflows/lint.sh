#!/usr/bin/env bash
# actionlint + zizmor over a repository's workflows and composite actions (GitHub's and Forgejo's directories).
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/common.sh"
ACTIONLINT_IMAGE=rhysd/actionlint:1.7.12@sha256:b1934ee5f1c509618f2508e6eb47ee0d3520686341fec936f3b79331f9315667
ZIZMOR_IMAGE=ghcr.io/zizmorcore/zizmor:1.33.1@sha256:ecd3ffe6158de1322e05a044ed43749bee12b1dccb7e1a7859bc6ac4b2a1c516
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
cd "${WORKING_DIRECTORY:-.}"
FAIL_ON=${FAIL_ON:-medium}
[[ $FAIL_ON =~ ^(informational|low|medium|high)$ ]] || die "fail-on must be informational, low, medium or high, got '$FAIL_ON'"
out=${RUNNER_TEMP:?}/ci-steps-lint-workflows && mkdir -p "$out"

# Run a tool from a local binary (CI_STEPS_<TOOL>: runners without docker) or its pinned image, in this directory.
tool() { # var image args...
  local bin=${!1:-} image=$2; shift 2
  if [[ -n $bin ]]; then "$bin" "$@"
  else docker run --rm -v "$PWD:/repo:ro" -v "$here:/ci-steps:ro" -w /repo ${GH_TOKEN:+-e GH_TOKEN} "$image" "$@"; fi
}

github=() forgejo=()
for f in .github/workflows/*.yml .github/workflows/*.yaml; do [[ -f $f ]] && github+=("$f"); done
for f in .forgejo/workflows/*.yml .forgejo/workflows/*.yaml; do [[ -f $f ]] && forgejo+=("$f"); done
rc=0

# uses: $/path is this repository at the running commit (GitHub, July 2026). actionlint 1.7.12 doesn't know it yet
# (rhysd/actionlint#711): its two messages about that are left out, and only those. Nor does it know concurrency's
# queue: max (GitHub, May 2026).
self_repo=(-ignore 'unexpected key "queue" for "concurrency" section'
  -ignore 'specifying action "\$/[^"@]+" in invalid format because ref is missing'
  -ignore 'reusable workflow call "\$/\.github/workflows/[^"@]+" at "uses" is not following the format')
if [[ ${ACTIONLINT:-true} == true ]]; then
  if (( ${#github[@]} + ${#forgejo[@]} == 0 )); then
    echo "no workflows in .github/workflows or .forgejo/workflows: actionlint skipped"
  fi
  for f in .github/actionlint.yaml .github/actionlint.yml; do
    if [[ -f $f ]]; then echo "::notice file=$f::actionlint reads $f, which can turn checks off for a path: review changes to it like code"; fi
  done
  if (( ${#github[@]} > 0 )); then
    echo "::group::actionlint (${#github[@]} GitHub workflows)"
    tool CI_STEPS_ACTIONLINT "$ACTIONLINT_IMAGE" -color "${self_repo[@]}" "${github[@]}" || { rc=1; echo "::error::actionlint found problems (above)"; }
    echo "::endgroup::"
  fi
  if (( ${#forgejo[@]} > 0 )); then
    # Forgejo runner labels are whatever the admin registered (docker, ubuntu-22.04, …): not GitHub's list.
    echo "::group::actionlint (${#forgejo[@]} Forgejo workflows; runner labels and uses: URLs not checked)"
    tool CI_STEPS_ACTIONLINT "$ACTIONLINT_IMAGE" -color -ignore 'label ".+" is unknown' -ignore 'specifying action "https?://[^"]+" in invalid format' "${forgejo[@]}" \
      || { rc=1; echo "::error::actionlint found problems (above)"; }
    echo "::endgroup::"
  fi
fi

if [[ ${ZIZMOR:-true} == true ]]; then
  args=(--min-severity "$FAIL_ON" --collect=all)  # all: also a committed workflow that .gitignore names
  if [[ -n ${CONFIG:-} ]]; then
    [[ -f $CONFIG ]] || die "zizmor config $CONFIG not found"
    args+=(--config "$CONFIG")
  elif [[ -z $(ls .github/zizmor.yml .github/zizmor.yaml zizmor.yml zizmor.yaml 2>/dev/null) ]]; then
    # No policy of its own: ours, or every workflow copied from ci-steps' examples would fail for its @v1.
    echo "zizmor: no .github/zizmor.yml here, using ci-steps' policy (pin every action by commit, except ci-steps@v1)"
    if [[ -n ${CI_STEPS_ZIZMOR:-} ]]; then args+=(--config "$here/zizmor.yml"); else args+=(--config /ci-steps/zizmor.yml); fi
  fi
  # Online audits ask api.github.com about the actions used: only with a github.com token.
  if [[ -n ${TOKEN:-} && ${GITHUB_SERVER_URL:-https://github.com} == https://github.com && -z ${ACT:-} ]]; then
    export GH_TOKEN=$TOKEN
  else
    args+=(--offline); echo "zizmor: offline audits only (no github.com token here)"
  fi
  # zizmor finds .github/workflows and action.yml files under "."; Forgejo's workflow files are passed by name.
  inputs=(. ${forgejo[@]+"${forgejo[@]}"})
  echo "::group::zizmor (fails at $FAIL_ON and above)"
  set +e; tool CI_STEPS_ZIZMOR "$ZIZMOR_IMAGE" "${args[@]}" --format plain "${inputs[@]}"; z=$?; set -e
  echo "::endgroup::"
  # 0: nothing at fail-on or above; 10-14: findings (10 + highest severity); anything else: zizmor itself failed.
  if (( z >= 10 )); then rc=1; echo "::error::zizmor found $FAIL_ON-or-worse problems (above; https://docs.zizmor.sh/audits/ explains each)"
  elif (( z != 0 )); then rc=1; echo "::error::zizmor failed (exit $z)"; fi
  sargs=("${args[@]}"); sargs[1]=informational   # the SARIF gets every finding, like other scanners' reports
  if tool CI_STEPS_ZIZMOR "$ZIZMOR_IMAGE" "${sargs[@]}" --no-exit-codes --format sarif "${inputs[@]}" >"$out/zizmor.sarif" 2>/dev/null \
    && jq -e .runs "$out/zizmor.sarif" >/dev/null 2>&1; then
    echo "sarif=$out/zizmor.sarif" >>"$GITHUB_OUTPUT"
  fi
fi
exit $rc
