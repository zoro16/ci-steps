# shellcheck shell=bash
# Shared helpers for ci-steps scripts. Source it; don't execute it.
# Needs: bash, curl, jq. Writes to GITHUB_ENV and records state under RUNNER_TEMP.
set -euo pipefail

die() { echo "::error::$*" >&2; exit 1; }
# Run "$@" in place of this script; with TEST_LOG set, also copy its output there and mark the start in TEST_LOG.start
# (for lib/test-summary.sh). Fails closed: the command's own status, and an error if the log can't be written.
run_logged() {
  if [[ -n ${TEST_LOG:-} ]]; then
    touch "$TEST_LOG.start" || die "can't write $TEST_LOG.start"
    "$@" 2>&1 | tee "$TEST_LOG"
    exit  # with the pipeline's status (errexit already exits on a failure; this never turns one into success)
  fi
  exec "$@"
}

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

# Where downloaded tools are kept between runs: CI_STEPS_CACHE (persistent, e.g. self-hosted) or the job's temp dir.
cache_dir() {
  local d="${CI_STEPS_CACHE:-${RUNNER_TEMP:?}}/$1"
  mkdir -p "$d" && printf '%s' "$d"
}

# fetch URL SHA256 DEST: download once into DEST, verify the checksum on every run (a tampered cached copy is caught too).
fetch() {
  local url=$1 sum=$2 dest=$3
  if [[ ! -f $dest ]]; then curl -fsSL --retry 3 -o "$dest.part" "$url" && mv "$dest.part" "$dest"; fi
  echo "$sum  $dest" | sha256sum -c --quiet - || { rm -f "$dest"; die "checksum mismatch for $url"; }
}

# arch: amd64 | arm64
arch() {
  case $(uname -m) in
    x86_64) echo amd64 ;;
    aarch64|arm64) echo arm64 ;;
    *) die "unsupported architecture $(uname -m)" ;;
  esac
}

# apt_install PKG...: install Debian/Ubuntu packages. With CI_STEPS_CACHE the package
# lists and .debs are kept there, so repeat runs don't download them again.
apt_install() {
  command -v apt-get >/dev/null || die "apt-get not found: install $* on this runner first"
  local sudo='' opts=()
  [[ $(id -u) == 0 ]] || sudo=sudo
  if [[ -n ${CI_STEPS_CACHE:-} ]]; then
    local c; c=$(cache_dir apt)
    mkdir -p "$c/lists/partial" "$c/archives/partial"
    opts=(-o "Dir::State::Lists=$c/lists" -o "Dir::Cache::Archives=$c/archives")
    # Refresh the lists at most once a day.
    [[ -n $(find "$c/lists" -maxdepth 1 -name '*Packages*' -mtime -1 -print -quit) ]] || $sudo apt-get "${opts[@]}" update -qq
  else
    $sudo apt-get update -qq
  fi
  $sudo env DEBIAN_FRONTEND=noninteractive apt-get "${opts[@]}" install -y -qq --no-install-recommends "$@" >/dev/null
}

# version_tags VERSION LATEST: the image tags a SemVer gets (without the repository), one per line.
# 1.2.3 -> 1.2.3, 1.2, 1 (+ latest with LATEST auto|true); 1.2.3-rc.1 -> 1.2.3-rc.1 (+ latest only with LATEST true).
version_tags() {
  [[ $1 =~ ^([0-9]+)\.([0-9]+)\.([0-9]+)(-[0-9A-Za-z.-]+)?(\+.*)?$ ]] || die "not a semver: '$1'"
  local major=${BASH_REMATCH[1]} minor=${BASH_REMATCH[2]} pre=${BASH_REMATCH[4]}
  echo "${1//+/_}"   # '+' is not allowed in docker tags
  if [[ -z $pre ]]; then echo "$major.$minor"; echo "$major"; fi
  if [[ $2 == true || ($2 == auto && -z $pre) ]]; then echo latest; fi
}

# tree_tag: tag naming the source tree of HEAD. A merge, squash or fast-forward of main into a release branch keeps
# the tree, so release/docker-promote finds the image CD built for exactly this content.
tree_tag() { echo "tree-$(git rev-parse 'HEAD^{tree}')"; }

# Report the vulnerabilities in a Trivy JSON report (run without --ignore-unfixed) that have no fixed version: the
# gate's ignore-unfixed keeps them from failing the build, so list them per package as a warning, in the log and in
# the step summary. A package whose CVEs stay here (will_not_fix, end_of_life) is one to replace. Prints the count
# to "unfixed=" in GITHUB_OUTPUT. Args: report, what was scanned, the severities scanned.
trivy_unfixed() {
  local report=$1 what=$2 sev=$3 n rows
  n=$(jq '[.Results[]?.Vulnerabilities[]? | select((.FixedVersion // "") == "")] | length' "$report" 2>/dev/null) || {
    echo "::warning::could not read the unfixed-vulnerability report for $what"; return 0; }
  echo "unfixed=$n" >>"$GITHUB_OUTPUT"
  if [[ $n == 0 ]]; then echo "no $sev vulnerabilities without a fix in $what"; return 0; fi
  rows=$(jq -r '[.Results[]?.Vulnerabilities[]? | select((.FixedVersion // "") == "")]
    | group_by(.PkgName) | map({pkg: .[0].PkgName, ver: .[0].InstalledVersion, n: length,
        crit: (map(select(.Severity == "CRITICAL")) | length),
        status: (map(.Status // "unknown") | unique | join(", ")), ids: (map(.VulnerabilityID) | unique)})
    | sort_by(-.crit, -.n)[]
    | "| \(.pkg) | \(.ver) | \(.n)\(if .crit > 0 then " (\(.crit) critical)" else "" end) | \(.status) | \(.ids[:3] | join(", "))\(if (.ids | length) > 3 then ", …" else "" end) |"' "$report")
  echo "::warning title=Unfixed vulnerabilities::$n $sev vulnerabilities in $what have no fixed version, so they don't fail the build (ignore-unfixed): $(cut -d'|' -f2 <<<"$rows" | sed 's/ //g' | head -10 | paste -sd, - | sed "s/,/, /g")$( (( $(wc -l <<<"$rows") > 10 )) && echo ", …"). See the step summary; a package that never gets a fix is one to replace."
  local table
  table=$(printf '| Package | Installed | Unfixed | Status | Vulnerabilities |\n|---|---|---|---|---|\n%s\n' "$rows")
  echo "Unfixed $sev vulnerabilities in $what (not failing the build):"; echo "$table"
  { echo "### Unfixed vulnerabilities in \`$what\`"; echo
    echo "$n at $sev with no fixed version. They don't fail the build (\`ignore-unfixed\`). Status \`will_not_fix\` or \`end_of_life\` means none is coming: replace the package or its base image."
    echo; echo "$table"; } >>"$GITHUB_STEP_SUMMARY"
}
