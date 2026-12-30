# shellcheck shell=bash
# Shared by deploy/terraform and deploy/terraform-targets. Source it after lib/common.sh.
# shellcheck disable=SC2034 # DRIVER_PATH, BASE_SHA and COMMENT_BOT are for the scripts that source this

# role_key ARN: "<account>:<role name, lower case>". IAM role names are unique per account whatever their path, and
# case-insensitive, so arn:aws:iam::1:role/Ci and arn:aws:iam::1:role/x/ci name the same role.
role_key() {
  [[ $1 =~ ^arn:aws(-[a-z]+)*:iam::([0-9]{12}):role/(.+/)?([A-Za-z0-9+=,.@_-]+)$ ]] \
    || die "not an IAM role ARN: '$1' (arn:aws:iam::<account>:role/<name>)"
  printf '%s:%s' "${BASH_REMATCH[2]}" "$(tr '[:upper:]' '[:lower:]' <<<"${BASH_REMATCH[4]}")"
}

# check_roles PLAN_ROLE APPLY_ROLE: both valid role ARNs (APPLY_ROLE may be empty) that are not the same role.
check_roles() {
  local plan=$1 apply=$2
  [[ -n $plan ]] || die "plan-role is required: the read-only role for plans and drift checks"
  role_key "$plan" >/dev/null
  [[ -n $apply ]] || return 0
  [[ $(role_key "$plan") != "$(role_key "$apply")" ]] \
    || die "plan-role and apply-role are the same role ($apply). Pull requests are planned with plan-role, so they could apply: give plans their own read-only role, and trust apply-role only on the branch that applies."
}

# resolve_driver: set DRIVER_PATH to the driver (DRIVER, a path in the checkout) and export TF_REPO, the checkout.
# On pull requests it is the driver as it is on the base branch, unless DRIVER_FROM_PR is true: the pull request
# can't change the script that lists the targets, computes the plan ids and writes the plan comments.
resolve_driver() {
  local driver=${DRIVER:?DRIVER is required} copy
  [[ $driver =~ ^[A-Za-z0-9_][A-Za-z0-9_./-]*$ && $driver != *..* ]] \
    || die "driver must be a relative path in the repository, got '$driver'"
  export TF_REPO=$PWD
  if [[ ${GITHUB_EVENT_NAME:-} == pull_request && ${DRIVER_FROM_PR:-false} != true ]]; then
    git rev-parse -q --verify 'HEAD^2' >/dev/null \
      || die "a pull request run must check out the pull request's merge commit (actions/checkout's default) with fetch-depth 2 or more"
    BASE_SHA=$(git rev-parse 'HEAD^1')
    git cat-file -e "$BASE_SHA:$driver" 2>/dev/null \
      || die "$driver is not on the base branch yet: merge it first, or set driver-from-pr: true for this pull request"
    copy="$(state_dir)/driver-base/${driver##*/}"
    mkdir -p "${copy%/*}" && git show "$BASE_SHA:$driver" >"$copy" && chmod 755 "$copy"
    DRIVER_PATH=$copy
    echo "driver: $driver as on the base branch (${BASE_SHA:0:12})"
  else
    [[ -f $driver ]] || die "no driver at $driver (input driver)"
    [[ -x $driver ]] || die "$driver is not executable: git update-index --chmod=+x $driver"
    DRIVER_PATH=$PWD/$driver
  fi
}

# Target names and plan ids end up in arguments, outputs and comment markers: keep them plain.
valid_target() { [[ $1 =~ ^[A-Za-z0-9_][A-Za-z0-9_./-]*$ && $1 != *..* && ${#1} -le 200 ]]; }
valid_plan_id() { [[ $1 =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$ ]]; }

# gh_api METHOD PATH [curl args...]: GitHub REST call with GH_TOKEN; the response body on stdout, fails unless 2xx.
# The token goes in through a file descriptor (bash 3.2 closes <(...) in nested functions), since stdin can be the body.
gh_api() {
  local method=$1 path=$2; shift 2
  curl_ok --retry 2 -X "$method" -H @/dev/fd/3 -H 'Accept: application/vnd.github+json' \
    -H 'X-GitHub-Api-Version: 2022-11-28' \
    -H 'Content-Type: application/json' "$@" "${GITHUB_API_URL:-https://api.github.com}$path" 3<<<"Authorization: Bearer ${GH_TOKEN:?}"
}

# gh_list PATH: every item of a paged GitHub list (100 a page) as one JSON array. Fails if any page does (explicitly:
# set -e is off in a function called with "|| die").
gh_list() {
  local path=$1 page=1 sep='?' all='[]' got
  [[ $path == *\?* ]] && sep='&'
  while :; do
    got=$(gh_api GET "$path${sep}per_page=100&page=$page") || return 1
    all=$(jq -cs '.[0] + .[1]' <<<"$all $got") || return 1 # stdin: an argument is capped at 128 KiB on Linux
    [[ $(jq length <<<"$got") -eq 100 ]] || break
    page=$((page + 1))
  done
  printf '%s' "$all"
}

# The comments that carry each target's reviewed plan. Only comments by this bot count: anyone can write the marker.
COMMENT_BOT='github-actions[bot]'
plan_marker() { printf '<!-- ci-steps:terraform target=%s ' "$1"; }
