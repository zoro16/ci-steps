# shellcheck shell=bash
# Shared helpers for ci-steps scripts. Source it; don't execute it.
# Needs: bash, curl (jq is fetched when missing). Writes to GITHUB_ENV and records state under RUNNER_TEMP.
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

# export_var NAME VALUE: add a (non-secret) variable to the job env, recorded for auth/cleanup. The value goes in with a
# random delimiter, so a newline in it can't add other variables (NAME=x then BASH_ENV=… on the next line).
export_var() {
  local name=$1 value=$2 delim
  [[ $name =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || die "invalid env var name: '$name'"
  [[ $name =~ ^(PATH|BASH_ENV|ENV|IFS|SHELLOPTS|LD_.*|DYLD_.*|NODE_OPTIONS|GITHUB_.*|RUNNER_.*|ACTIONS_.*)$ ]] \
    && die "refusing to overwrite reserved env var '$name'"
  delim="ci_steps_$(head -c 16 /dev/urandom | od -An -tx1 | tr -d ' \n')"
  printf '%s<<%s\n%s\n%s\n' "$name" "$delim" "$value" "$delim" >>"${GITHUB_ENV:?GITHUB_ENV not set}"
  echo "$name" >>"$(state_dir)/exported"
}

# oidc_token [AUDIENCE]: sets OIDC_TOKEN to a masked GitHub Actions OIDC JWT.
oidc_token() {
  [[ -n ${ACTIONS_ID_TOKEN_REQUEST_URL:-} ]] \
    || die "no OIDC token available: give the job 'permissions: id-token: write' (Forgejo: 'enable-openid-connect: true'); forked pull_request runs never get one"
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
  # A malformed line passes some sha256sum builds (macOS) as "nothing to check": insist on a real SHA-256.
  [[ $sum =~ ^[0-9a-f]{64}$ ]] || die "not a SHA-256 checksum for $url: '$sum'"
  if [[ ! -f $dest ]]; then curl -fsSL --retry 3 -o "$dest.part" "$url" && mv "$dest.part" "$dest"; fi
  echo "$sum  $dest" | sha256_check || { rm -f "$dest"; die "checksum mismatch for $url"; }
}

# sha256_check: sha256sum -c on stdin's "SUM  FILE" lines, quietly; shasum where sha256sum is missing (older macOS).
sha256_check() {
  if command -v sha256sum >/dev/null; then sha256sum -c --status -; else shasum -a 256 -c --status -; fi
}

# install_kubectl VERSION: put kubectl VERSION (vX.Y.Z, checksum-verified, cached) first on PATH, for this step and
# later ones. v1.38.0's checksums are pinned here; other versions use the .sha256 file published beside the binary.
install_kubectl() {
  local v=$1 sum bin bindir
  [[ $v =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "kubectl version must be vX.Y.Z, got '$v'"
  case $(arch) in
    amd64) sum=1926169e7cc6b4db41157ea544fb523ef2bf610602d2685839e5628fea9c6cdd ;;
    arm64) sum=221b7e17e75568a6b65f8c73e8c2db5392784c0083328b83e9c80e603817eee0 ;;
  esac
  [[ $v == v1.38.0 ]] || sum=$(curl -fsSL --retry 3 "https://dl.k8s.io/release/$v/bin/linux/$(arch)/kubectl.sha256")
  bin="$(cache_dir bin)/kubectl-$v"
  fetch "https://dl.k8s.io/release/$v/bin/linux/$(arch)/kubectl" "$sum" "$bin"
  bindir="$(state_dir)/bin"
  chmod +x "$bin" && mkdir -p "$bindir" && ln -sf "$bin" "$bindir/kubectl"
  export PATH="$bindir:$PATH" && echo "$bindir" >>"${GITHUB_PATH:?}"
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
# the step summary. A package whose CVEs stay here (will_not_fix, end_of_life) is one to replace. Adds the count to
# UNFIXED. Args: report, what was scanned, the severities scanned.
UNFIXED=0
trivy_unfixed() {
  local report=$1 what=$2 sev=$3 n rows
  n=$(jq '[.Results[]?.Vulnerabilities[]? | select((.FixedVersion // "") == "")] | length' "$report" 2>/dev/null) || {
    echo "::warning::could not read the unfixed-vulnerability report for $what"; return 0; }
  UNFIXED=$((UNFIXED + n))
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

# forge: github | forgejo (Forgejo and Gitea Actions; their runners set FORGEJO_* / GITEA_ACTIONS beside the
# GITHUB_* names). GitHub Enterprise Server counts as github.
forge() {
  if [[ -n ${FORGEJO_SERVER_URL:-}${FORGEJO_ACTIONS:-}${GITEA_ACTIONS:-} ]]; then echo forgejo; else echo github; fi
}

# Every action needs jq; GitHub's images have it, Forgejo's default runner image (node:*-bookworm) doesn't: fetch
# jq 1.8.2 (checksum-verified, cached) onto PATH for this step, and later ones.
if ! command -v jq >/dev/null 2>&1 && [[ -z ${CI_STEPS_NO_JQ_FETCH:-} ]]; then
  case $(uname -s)/$(arch) in
    Linux/amd64) jq_sum=b1c22172dd303f3be49e935aa56aa48a8b7a46e0bc838b4997d3bb451495870f jq_os=linux-amd64 ;;
    Linux/arm64) jq_sum=8b85c817833814ddca00a144c33705546355afccf0cf39b188f3cdb48b852309 jq_os=linux-arm64 ;;
    Darwin/amd64) jq_sum=e94b266e3c26690550006abe63152b782280f4e14374accdf04cbde844f00bc0 jq_os=macos-amd64 ;;
    Darwin/arm64) jq_sum=2d75340ba57a4b4b4c8708a21c2dc8e958a48aaa8bba13b27f77f6e4c0eca07e jq_os=macos-arm64 ;;
    *) die "jq is not installed and ci-steps has no jq download for $(uname -s)/$(arch)" ;;
  esac
  jq_dir=$(cache_dir jq-1.8.2)
  fetch "https://github.com/jqlang/jq/releases/download/jq-1.8.2/jq-$jq_os" "$jq_sum" "$jq_dir/jq"
  chmod +x "$jq_dir/jq"
  PATH=$jq_dir:$PATH
  [[ -n ${GITHUB_PATH:-} ]] && echo "$jq_dir" >>"$GITHUB_PATH"
  unset jq_sum jq_os jq_dir
fi
