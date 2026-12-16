# shellcheck shell=bash
# Shared helpers for ci-steps scripts. Source it; don't execute it.
# Needs: bash, curl, jq. Writes to GITHUB_ENV and records state under RUNNER_TEMP.
set -euo pipefail

die() { echo "::error::$*" >&2; exit 1; }

# Mask every line of a value in the job log.
mask() {
  local line
  while IFS= read -r line; do
    [[ -n $line ]] && echo "::add-mask::$line"
  done <<<"$1"
  return 0
}

# Private per-job scratch dir; auth/cleanup removes it.
state_dir() {
  local d="${RUNNER_TEMP:?RUNNER_TEMP not set}/ci-steps"
  mkdir -p "$d" && chmod 700 "$d"
  printf '%s' "$d"
}

# export_secret NAME VALUE: mask it, add it to the job env and record the name so auth/cleanup can blank it.
export_secret() {
  local name=$1 value=$2 delim
  [[ $name =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || die "invalid env var name: '$name'"
  # Names that would let a value hijack the runner or later steps.
  [[ $name =~ ^(PATH|BASH_ENV|ENV|IFS|SHELLOPTS|LD_.*|DYLD_.*|NODE_OPTIONS|GITHUB_.*|RUNNER_.*|ACTIONS_.*)$ ]] \
    && die "refusing to overwrite reserved env var '$name'"
  mask "$value"
  delim="ci_steps_$(head -c 16 /dev/urandom | od -An -tx1 | tr -d ' \n')"
  printf '%s<<%s\n%s\n%s\n' "$name" "$delim" "$value" "$delim" >>"${GITHUB_ENV:?GITHUB_ENV not set}"
  echo "$name" >>"$(state_dir)/exported"
}

# oidc_token [AUDIENCE]: sets OIDC_TOKEN to a masked GitHub Actions OIDC JWT.
oidc_token() {
  [[ -n ${ACTIONS_ID_TOKEN_REQUEST_URL:-} ]] \
    || die "no OIDC token available: give the job 'permissions: id-token: write' (forked pull_request runs never get one)"
  local url=$ACTIONS_ID_TOKEN_REQUEST_URL
  [[ -n ${1:-} ]] && url+="&audience=$(jq -rn --arg a "$1" '$a|@uri')"
  OIDC_TOKEN=$(curl -fsS --retry 3 -H "Authorization: bearer ${ACTIONS_ID_TOKEN_REQUEST_TOKEN:?}" "$url" | jq -r '.value // empty')
  [[ -n $OIDC_TOKEN ]] || die "OIDC token request returned no token"
  mask "$OIDC_TOKEN"
}

# node_pm: print npm | pnpm | yarn | yarn-berry for the current directory, from its lockfile.
node_pm() {
  if [[ -f pnpm-lock.yaml ]]; then echo pnpm
  elif [[ -f yarn.lock && -f .yarnrc.yml ]]; then echo yarn-berry
  elif [[ -f yarn.lock ]]; then echo yarn
  elif [[ -f package-lock.json || -f npm-shrinkwrap.json ]]; then echo npm
  else die "no lockfile in $(pwd): commit package-lock.json, pnpm-lock.yaml or yarn.lock"
  fi
}

# Pinned scanner images (shared by vuln-scan/*).
# shellcheck disable=SC2034
TRIVY_IMAGE=aquasec/trivy:0.77.0@sha256:6c905f47039ccead7e05e9c452b9a880e02d5a410d7eb6b70fa71fd9f7f54a36
# shellcheck disable=SC2034
GITLEAKS_IMAGE=ghcr.io/gitleaks/gitleaks:v8.30.1@sha256:c00b6bd0aeb3071cbcb79009cb16a60dd9e0a7c60e2be9ab65d25e6bc8abbb7f
