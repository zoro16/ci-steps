# shellcheck shell=bash
# Shared helpers for ci-steps scripts. Source it; don't execute it.
# Needs: bash, curl (jq is fetched when missing). Writes to GITHUB_ENV and records state under RUNNER_TEMP.
set -euo pipefail

die() { echo "::error::$*" >&2; exit 1; }
# logged CMD...: run CMD, copy its output to the file $TEST_LOG, and return CMD's status (or tee's, if the log can't be
# written). It ends when CMD does. "CMD | tee" would also wait for every process CMD left in the background (./server &),
# because each holds the pipe: here tee gets 2 seconds to write the rest, and then stays behind to serve them.
logged() {
  local rc=0 log_rc=0 tee i pipe=$TEST_LOG.pipe
  rm -f "$pipe"
  mkfifo "$pipe" || die "can't write $pipe"
  tee "$TEST_LOG" <"$pipe" &
  tee=$!
  set +e
  (set -e; "$@") >"$pipe" 2>&1
  rc=$?
  set -e
  rm -f "$pipe"
  for i in 1 2 3 4 5 6 7 8 9 10; do
    kill -0 "$tee" 2>/dev/null || { wait "$tee" || log_rc=$?; break; }
    [[ $i == 10 ]] || sleep 0.2
  done
  [[ $rc != 0 ]] || rc=$log_rc
  return "$rc"
}
# Run "$@" in place of this script; with TEST_LOG set, also copy its output there and mark the start in TEST_LOG.start
# (for lib/test-summary.sh). Fails closed: the command's own status, and an error if the log can't be written.
run_logged() {
  if [[ -n ${TEST_LOG:-} ]]; then
    mark_start "$TEST_LOG.start" || die "can't write $TEST_LOG.start"
    logged "$@"
    exit  # with logged's status (errexit already exits on a failure; this never turns one into success)
  fi
  exec "$@"
}

# mark_start FILE: FILE, dated 2 seconds ago. "find -newer FILE" and "[[ X -nt FILE ]]" compare whole seconds on
# BusyBox and bash 3.2, so a report written in the same second as a mark made now would not count as newer.
mark_start() {
  local stamp
  stamp=$(jq -rn 'now - 2 | floor | strftime("%Y%m%d%H%M.%S")') || return 1  # UTC
  TZ=UTC0 touch -t "$stamp" "$1"
}

# Mask every line of a value in the job log.
mask() {
  local line
  while IFS= read -r line; do
    [[ -n $line ]] || continue
    echo "::add-mask::${line//%/%25}"  # GitHub's runner decodes %25, %0A and %0D in a command
    [[ $line != *%* ]] || echo "::add-mask::$line"  # Forgejo's masks the log with the text as it is
  done <<<"$1"
  return 0
}

# Private per-job scratch dir; auth/cleanup removes it.
state_dir() {
  local d="${RUNNER_TEMP:?RUNNER_TEMP not set}/ci-steps"
  mkdir -p "$d" && chmod 700 "$d"
  printf '%s' "$d"
}

# proc_name PID: the command name of process PID, or nothing when there is none: /proc on Linux (BusyBox ps has no
# -p), ps elsewhere (macOS prints the whole path).
proc_name() {
  [[ $1 =~ ^[0-9]+$ ]] || return 0
  if [[ -r /proc/$1/comm ]]; then
    # A zombie has ended; it only waits for a parent that never asks (a container whose first process doesn't).
    grep -q '^State:[[:space:]]*Z' "/proc/$1/status" 2>/dev/null || cat "/proc/$1/comm" 2>/dev/null || true
  elif [[ ! -d /proc/self ]]; then ps -p "$1" -o comm= 2>/dev/null || true
  fi
}

# ssh_home: the home directory ssh takes ~/.ssh from (the account's, which a container job's $HOME isn't), or nothing
# when it is $HOME or can't be found. CI_STEPS_PW_HOME overrides it (tests).
ssh_home() {
  local user home=${CI_STEPS_PW_HOME:-}
  if [[ -z $home ]]; then
    user=$(id -un 2>/dev/null) || return 0
    [[ $user =~ ^[A-Za-z0-9._][A-Za-z0-9._-]*$ ]] || return 0
    eval "home=~$user"
  fi
  [[ $home == /* && $home != "$HOME" ]] && printf '%s' "$home"
  return 0
}

# ssh_include CONFIG: have ssh read CONFIG; auth/cleanup takes it out again. ssh reads ~/.ssh/config from the account's
# home directory, not $HOME (in a container job they differ: /root and /github/home), so it goes into both. Include must
# come first: ssh uses the first value it finds for each option.
ssh_include() {
  local config=$1 home
  for home in "$HOME" "$(ssh_home)"; do
    [[ -n $home ]] || continue
    mkdir -p "$home/.ssh" && chmod 700 "$home/.ssh"
    if ! grep -qxF "Include $config" "$home/.ssh/config" 2>/dev/null; then
      { printf 'Include %s\n' "$config"; cat "$home/.ssh/config" 2>/dev/null || true; } >"$home/.ssh/config.new" && mv "$home/.ssh/config.new" "$home/.ssh/config"
    fi
  done
  echo "$config" >>"$(state_dir)/ssh-includes"
}

# export_secret NAME VALUE: mask it, add it to the job env and record the name so auth/cleanup can blank it.
# read_lines NAME: the lines of stdin into the array NAME, as mapfile -t NAME would (bash 3.2 has no mapfile).
read_lines() {
  [[ $1 =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || die "read_lines: bad array name '$1'"
  local _line
  eval "$1=()"
  while IFS= read -r _line || [[ -n $_line ]]; do eval "$1+=(\"\$_line\")"; done
}

# version_sort: sort stdin's lines by the numbers in them (1.10.0 after 1.9.2), like GNU sort -V, which BusyBox lacks.
version_sort() {
  awk '{
    k = ""; s = $0
    while (match(s, /[0-9]+/)) {
      k = k substr(s, 1, RSTART - 1) substr("0000000000", 1, RLENGTH < 10 ? 10 - RLENGTH : 0) substr(s, RSTART, RLENGTH)
      s = substr(s, RSTART + RLENGTH)
    }
    print k s "\t" $0
  }' | LC_ALL=C sort | cut -f2-
}

# glob_paths PATTERN: set GLOB_PATHS to the paths the glob PATTERN matches (none when nothing does), split on IFS like
# an unquoted $PATTERN, with ** as under globstar: any number of directories. bash 3.2 has no globstar: there each **/
# is tried as nothing, */, */*/ ... down to the deepest directory.
glob_paths() {
  local restore
  restore=$(shopt -p nullglob || true; shopt -p globstar 2>/dev/null || true)
  shopt -s nullglob
  GLOB_PATHS=()
  if [[ $1 != *'**'* ]] || shopt -s globstar 2>/dev/null; then  # portable: bash 3.2 takes the else branch
    # shellcheck disable=SC2206 # glob expansion intended
    GLOB_PATHS=($1)
  else
    _glob_levels "$1"
  fi
  eval "$restore"
}
_glob_levels() {
  local p=$1 head tail base depth k stars='' x
  [[ $p == '**' || $p == *'/**' ]] && p="$p/*"
  if [[ $p != *'**/'* ]]; then
    # A level without wildcards left is a plain path: keep it only if it exists, as the glob would.
    for x in ${p//\*\*/*}; do [[ -e $x || -L $x ]] && GLOB_PATHS+=("$x"); done
    return 0
  fi
  head=${p%%'**/'*} tail=${p#*'**/'}
  # The directories below the part of the pattern without wildcards: their depth bounds what **/ stands for.
  base=${head%%[*?[]*}
  if [[ $base == */* ]]; then base=${base%/*}; base=${base:-/}; else base=.; fi
  depth=$( { find "$base" -type d 2>/dev/null || true; } | awk -F/ -v b="$base" 'BEGIN { n = split(b, x, "/") } NF - n > m { m = NF - n } END { print m + 1 }')
  for ((k = 0; k <= depth; k++)); do
    _glob_levels "$head$stars$tail"
    stars+='*/'
  done
}

# rewrite FILE COMMAND [ARGS...]: replace FILE's content with the output of COMMAND ARGS FILE, keeping its mode. The
# portable stand-in for sed -i, which GNU and BSD sed spell differently: rewrite "$f" sed -E 's/a/b/'.
rewrite() {
  local f=$1 tmp rc=0
  shift
  tmp=$(mktemp "$(state_dir)/rewrite.XXXXXX")
  { "$@" "$f" >"$tmp" && cat "$tmp" >"$f"; } || rc=$?
  rm -f "$tmp"
  return "$rc"
}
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
  local url=$ACTIONS_ID_TOKEN_REQUEST_URL hdr
  if [[ -n ${1:-} ]]; then url="$url&audience=$(printf '%s' "$1" | jq -sRr @uri)"; fi
  # The request token mints tokens for any audience: it goes to curl in a 0600 file, not on the command line.
  hdr=$(mktemp "$(state_dir)/oidc.XXXXXX") && chmod 600 "$hdr"
  printf 'Authorization: bearer %s\n' "${ACTIONS_ID_TOKEN_REQUEST_TOKEN:?}" >"$hdr"
  OIDC_TOKEN=$(curl -fsS --retry 3 -H "@$hdr" "$url" | jq -r '.value // empty') || OIDC_TOKEN=''
  rm -f "$hdr"
  [[ -n $OIDC_TOKEN ]] || die "the OIDC token request returned no token"
  mask "$OIDC_TOKEN"
}

# node_lockfile: print the path of the lockfile that covers the current directory: its own, or the one of the workspace
# it belongs to. A lockfile further up that isn't a workspace's says nothing about this package.
node_lockfile() {
  local d=$PWD f
  while :; do
    if [[ $d == "$PWD" || -f $d/pnpm-workspace.yaml ]] || jq -e '.workspaces' "$d/package.json" >/dev/null 2>&1; then
      for f in pnpm-lock.yaml yarn.lock package-lock.json npm-shrinkwrap.json; do
        if [[ -f $d/$f ]]; then echo "$d/$f"; return; fi
      done
    fi
    if [[ $d == / || -e $d/.git || $d == "${GITHUB_WORKSPACE:-}" ]]; then break; fi
    d=$(dirname "$d")
  done
  die "no lockfile in $PWD, nor in a workspace above it: commit package-lock.json, pnpm-lock.yaml or yarn.lock"
}

# node_pm [LOCKFILE]: print npm | pnpm | yarn | yarn-berry for the current directory, from its lockfile. Assign it
# (pm=$(node_pm)): in case $(node_pm) a missing lockfile goes unnoticed.
node_pm() {
  local f
  f=${1:-$(node_lockfile)} || exit 1
  case ${f##*/} in
    pnpm-lock.yaml) echo pnpm ;;
    yarn.lock) if [[ -f ${f%/*}/.yarnrc.yml ]]; then echo yarn-berry; else echo yarn; fi ;;
    *) echo npm ;;
  esac
}

# Pinned scanner images (shared by vuln-scan/*).
# shellcheck disable=SC2034
TRIVY_IMAGE=aquasec/trivy:0.77.0@sha256:6c905f47039ccead7e05e9c452b9a880e02d5a410d7eb6b70fa71fd9f7f54a36
# shellcheck disable=SC2034
GITLEAKS_IMAGE=ghcr.io/gitleaks/gitleaks:v8.30.1@sha256:c00b6bd0aeb3071cbcb79009cb16a60dd9e0a7c60e2be9ab65d25e6bc8abbb7f
# setup/docker: the BuildKit daemon of the builder (buildx's own default, buildx-stable-1, pinned), and QEMU.
# shellcheck disable=SC2034
BUILDKIT_IMAGE=moby/buildkit:v0.35.2@sha256:806a47f64ca083ba5729962932a9a5221cce2caf09948e20e671161835091f0c
# shellcheck disable=SC2034
BINFMT_IMAGE=tonistiigi/binfmt:qemu-v10.2.3@sha256:400a4873b838d1b89194d982c45e5fb3cda4593fbfd7e08a02e76b03b21166f0

# Where downloaded tools are kept between runs: CI_STEPS_CACHE (persistent, e.g. self-hosted) or the job's temp dir.
cache_dir() {
  local d="${CI_STEPS_CACHE:-${RUNNER_TEMP:?}}/$1"
  mkdir -p "$d" && printf '%s' "$d"
}

# curl_ok CURL-ARGS...: the response body on stdout; fails unless the final status is 2xx. For API calls that retry:
# some curl builds (macOS 27's 8.14.1) exit 0 with -f --retry after a refused connection or a 404, so curl's exit
# status alone can report a failed call as done. The body of a failed response is not shown.
curl_ok() {
  local out status rc=0
  out=$(mktemp "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/curl-ok.XXXXXX") || return 1
  status=$(curl -sS -o "$out" -w '%{http_code}' "$@") || rc=$?
  if [[ $rc != 0 || ! $status =~ ^2[0-9][0-9]$ ]]; then
    rm -f "$out"
    echo "request failed: HTTP status ${status:-none}, curl exit $rc" >&2
    return 1
  fi
  cat "$out" || rc=1
  rm -f "$out"
  return "$rc"
}

# fetch URL SHA256 DEST: download once into DEST, verify the checksum on every run (a tampered cached copy is caught too).
fetch() {
  local url=$1 sum=$2 dest=$3
  # A malformed line passes some sha256sum builds (macOS) as "nothing to check": insist on a real SHA-256.
  [[ $sum =~ ^[0-9a-f]{64}$ ]] || die "not a SHA-256 checksum for $url: '$sum'"
  if [[ ! -f $dest ]]; then curl -fsSL --retry 3 -o "$dest.part" "$url" && mv "$dest.part" "$dest"; fi
  [[ $(sha256_of "$dest") == "$sum" ]] || { rm -f "$dest"; die "checksum mismatch for $url"; }
}

# sha256_of [FILE]: the SHA-256 of FILE (default: stdin), in hex: sha256sum (GNU, BusyBox), else shasum (macOS).
sha256_of() {
  local out
  if command -v sha256sum >/dev/null; then out=$(sha256sum ${1+"$1"}); else out=$(shasum -a 256 ${1+"$1"}); fi || return 1
  printf '%s\n' "${out%% *}"
}

# --- Tools: every binary ci-steps downloads is in lib/tools.txt, with its SHA-256 per platform ---------------------

# tool_download NAME [VERSION]: download NAME (default: its version in lib/tools.txt) into the cache once and check
# its checksum on every run: TOOL_FILE is the checked download, TOOL_MEMBER the executable in it (- for the file
# itself). A version without sum lines is checked against the checksums the vendor publishes, with a notice; a
# vendor that publishes none gets only the pinned versions. A URL without a platform placeholder is one download for
# every platform (sum lines for "any").
tool_download() {
  local name=$1 ver=${2:-} table line default url sums os a plat file sum src dir
  table="$(dirname "${BASH_SOURCE[0]}")/tools.txt"
  line=$(awk -v n="$name" '$1 == "tool" && $2 == n' "$table")
  [[ -n $line ]] || die "ci-steps does not download '$name' (not in lib/tools.txt)"
  read -r _ _ default url TOOL_MEMBER sums <<<"$line"
  ver=$(tool_resolve "$name" "${ver:-$default}") || exit 1
  [[ $ver =~ ^[A-Za-z0-9][A-Za-z0-9._+-]*$ ]] || die "not a version of $name: '$ver'"
  case $(uname -s) in Linux) os=linux ;; Darwin) os=darwin ;; *) die "ci-steps has no $name for $(uname -s)" ;; esac
  # A tool with a {musl:...} placeholder has its own build for musl Linux (Alpine).
  if [[ $os == linux && $url == *'{musl:'* ]] && tool_musl; then os=linux-musl; fi
  a=$(arch)
  case $url in *'{os'* | *'{arch'* | *'{musl:'* | *'{platform:'*) plat=$os-$a ;; *) plat=any ;; esac
  url=$(tool_expand "$url" "$ver" "$os" "$a")
  file=${url##*/}
  sum=$(awk -v n="$name" -v v="$ver" -v p="$plat" '$1 == "sum" && $2 == n && $3 == v && $4 == p { print $5 }' "$table")
  if [[ -z $sum ]]; then
    [[ $sums != - ]] || die "$name $ver ($plat) is not pinned in lib/tools.txt, and $name publishes no checksums: pin it (test/tools.sh print $name $ver)"
    src=$(tool_expand "$sums" "$ver" "$os" "$a" "$url")
    sum=$(tool_published_sum "$src" "$file" "$ver" "$url") || die "no published checksum for $file at $src"
    echo "::notice::$name $ver is not pinned in lib/tools.txt: checked against the checksum $name publishes"
  fi
  dir=$(cache_dir "tools/$name/$ver/$plat")
  fetch "$url" "$sum" "$dir/$file"
  TOOL_FILE=$dir/$file
  [[ $TOOL_MEMBER == - ]] || TOOL_MEMBER=$(tool_expand "$TOOL_MEMBER" "$ver" "$os" "$a")
  TOOL_VERSION=$ver
}

# tool_fetch NAME [VERSION]: tool_download, then a fresh copy of the executable in this job's private state dir, made
# from the checked download each run and renamed into place (safe while another job runs one): TOOL_BIN is its path.
tool_fetch() {
  local out tmp member
  tool_download "$@"
  out="$(state_dir)/tools/$1-$TOOL_VERSION"
  mkdir -p "$out"
  tmp=$(mktemp -d "$out.XXXXXX")
  if [[ $TOOL_MEMBER == - ]]; then
    member=${TOOL_FILE##*/}
    cp "$TOOL_FILE" "$tmp/$member"
  else
    member=$TOOL_MEMBER
    case $TOOL_FILE in
      *.tar.gz | *.tgz) tar -xzf "$TOOL_FILE" -C "$tmp" "$member" ;;
      *.zip) unzip -oq "$TOOL_FILE" "$member" -d "$tmp" ;;
      *) die "lib/tools.txt: $1: no way to unpack ${TOOL_FILE##*/}" ;;
    esac || die "${TOOL_FILE##*/} has no $member"
  fi
  TOOL_BIN="$out/${member##*/}"
  chmod +x "$tmp/$member" && mv -f "$tmp/$member" "$TOOL_BIN"
  rm -r "${tmp:?}"
}

# tool_version NAME: NAME's default version in lib/tools.txt.
tool_version() { awk -v n="$1" '$1 == "tool" && $2 == n { print $3 }' "$(dirname "${BASH_SOURCE[0]}")/tools.txt"; }

# tool_resolve NAME SPEC: SPEC itself when it is one version; for a range, the newest version of NAME pinned in
# lib/tools.txt that it takes (what the vendor actions resolved online): latest, 7.x, 7.0.x, v2.x, '~> v2'.
tool_resolve() {
  local name=$1 spec=$2 start got
  case $spec in
    latest | '*') start='' ;;
    *.x) start=${spec%x} ;;
    '~> '*) start=${spec#'~> '}. ;;
    *) printf '%s\n' "$spec" && return 0 ;;
  esac
  [[ $start =~ ^(v?[0-9]+\.)*$ && $start != *..* ]] || die "$name: '$spec' is neither a version nor a range such as 1.x or '~> v1'"
  got=$(awk -v n="$name" '($1 == "tool" || $1 == "sum") && $2 == n { print $3 }' "$(dirname "${BASH_SOURCE[0]}")/tools.txt" \
    | awk -v p="$start" 'index($0, p) == 1 && !/-/' | version_sort | tail -1)
  [[ -n $got ]] || die "$name: no version pinned in lib/tools.txt is in '$spec': give an exact version"
  echo "::notice::$name '$spec': $got, the newest version pinned in ci-steps" >&2
  printf '%s\n' "$got"
}

# tool_install NAME [VERSION]: tool_fetch, then put it first on PATH as NAME, for this step and later ones.
tool_install() {
  local bindir
  tool_fetch "$@"
  bindir="$(state_dir)/bin"
  mkdir -p "$bindir" && ln -sf "$TOOL_BIN" "$bindir/$1"
  case ":$PATH:" in *":$bindir:"*) ;; *) export PATH="$bindir:$PATH" ;; esac
  if [[ -n ${GITHUB_PATH:-} ]]; then echo "$bindir" >>"$GITHUB_PATH"; fi
}

# tool_musl: this is a musl libc system (Alpine), where glibc builds don't run.
tool_musl() {
  local f
  for f in /lib/ld-musl-*.so.1; do [[ ! -e $f ]] || return 0; done
  return 1
}

# tool_expand TEMPLATE VERSION OS ARCH [URL]: fill in a lib/tools.txt template. OS is linux, linux-musl or darwin.
tool_expand() {
  local s=$1 v=$2 os=$3 a=$4 url=${5:-} out='' tok vals
  while [[ $s == *'{'* ]]; do
    out=$out${s%%\{*}
    s=${s#*\{}
    tok=${s%%\}*}
    s=${s#*\}}
    case $tok in
      version) out=$out$v ;;
      v) out=$out${v#v} ;;
      os) out=$out${os%-musl} ;;
      arch) out=$out$a ;;
      url) out=$out$url ;;
      os:*,*) vals=${tok#os:}; if [[ $os == linux* ]]; then out=$out${vals%%,*}; else out=$out${vals#*,}; fi ;;
      musl:*,*) vals=${tok#musl:}; if [[ $os == linux-musl ]]; then out=$out${vals%%,*}; else out=$out${vals#*,}; fi ;;
      platform:*,*,*,*)  # linux-amd64, linux-arm64, darwin-amd64, darwin-arm64
        vals=${tok#platform:},
        case ${os%-musl}-$a in linux-arm64) vals=${vals#*,} ;; darwin-amd64) vals=${vals#*,*,} ;; darwin-arm64) vals=${vals#*,*,*,} ;; esac
        out=$out${vals%%,*} ;;
      arch:*,*) vals=${tok#arch:}; if [[ $a == amd64 ]]; then out=$out${vals%%,*}; else out=$out${vals#*,}; fi ;;
      *) die "lib/tools.txt: unknown placeholder {$tok}" ;;
    esac
  done
  printf '%s' "$out$s"
}

# tool_published_sum SOURCE FILE VERSION [URL]: the SHA-256 the vendor publishes for FILE, from a checksums URL (a
# sha256sum list, or a file holding just the sum) or github:OWNER/REPO (the digest of release VERSION's asset). A list
# without FILE falls back to the asset digest when URL is a GitHub release download.
tool_published_sum() {
  local src=$1 file=$2 ver=$3 url=${4:-} sum re='^https://github\.com/([^/]+/[^/]+)/releases/download/([^/]+)/'
  case $src in
    github:*)
      sum=$(curl -fsSL --retry 3 -H 'Accept: application/vnd.github+json' "https://api.github.com/repos/${src#github:}/releases/tags/$ver" \
        | jq -r --arg f "$file" '.assets[] | select(.name == $f) | .digest // empty | sub("^sha256:"; "")') ;;
    *)
      sum=$(curl -fsSL --retry 3 "$src" | awk -v f="$file" '
        { n = $2; sub(/^\*/, "", n); sub(/^\.\//, "", n) }
        NF >= 2 && n == f { print $1; found = 1; exit }
        NR == 1 { first = $1 }
        END { if (!found && NR == 1 && first ~ /^[0-9a-f]+$/) print first }') ;;
  esac
  if [[ -z $sum && $src != github:* && $url =~ $re ]]; then
    sum=$(tool_published_sum "github:${BASH_REMATCH[1]}" "$file" "${BASH_REMATCH[2]}") || sum=''
  fi
  [[ $sum =~ ^[0-9a-f]{64}$ ]] && printf '%s' "$sum"
}

# install_kubectl VERSION: kubectl VERSION (vX.Y.Z) first on PATH, for this step and later ones (lib/tools.txt).
install_kubectl() {
  [[ $1 =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "kubectl version must be vX.Y.Z, got '$1'"
  tool_install kubectl "$1"
}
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

# version_lt A B: A is an older version than B in SemVer order (1.4.1-3 < 1.4.1-10 < 1.4.1; build metadata, also after
# the _ of an image tag, is ignored). False when they are equal or either isn't a version.
version_lt() {
  jq -en --arg a "$1" --arg b "$2" '
    def key: capture("^v?(?<n>[0-9]+\\.[0-9]+\\.[0-9]+)(-(?<p>[0-9A-Za-z.-]+))?([+_].*)?$")
      | [(.n | split(".") | map(tonumber)),
         (if .p == null then [1] else [0] + (.p | split(".") | map(if test("^[0-9]+$") then [0, tonumber] else [1, .] end)) end)];
    [$a, $b] | map([key]) | (.[0] | length == 1) and (.[1] | length == 1) and (.[0][0] < .[1][0])' >/dev/null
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
tree_tag() { local t; t=$(git rev-parse 'HEAD^{tree}') && echo "tree-$t"; }

# trivy_suppressed REPORT WHAT: list what .trivyignore hides in WHAT. Trivy's table names only the vulnerabilities among
# it, so an accepted misconfiguration or licence would go unnoticed. REPORT: JSON made with --show-suppressed.
trivy_suppressed() {
  local rows n row
  rows=$(jq -r '[.Results[]? | .Target as $t | .ExperimentalModifiedFindings[]? | .Finding as $f
    | "\(.Type) \($f.ID // $f.VulnerabilityID // $f.Name // $f.RuleID // "?") (\($f.Severity // "?")) in \($f.PkgName // $t)"] | unique[]' "$1" 2>/dev/null) || {
    echo "::warning::could not read what .trivyignore hides in $2"; return 0; }
  [[ -n $rows ]] || return 0
  n=$(grep -c . <<<"$rows")
  echo "hidden by .trivyignore in $2:"; echo "$rows"
  echo "::notice title=Ignored findings::.trivyignore hides $n finding(s) in $2: $(head -10 <<<"$rows" | paste -sd, - | sed 's/,/, /g')$( ((n <= 10)) || echo ', …')"
  { echo "### Hidden by .trivyignore in \`$2\`"; echo; while IFS= read -r row; do echo "- $row"; done <<<"$rows"; echo; } >>"$GITHUB_STEP_SUMMARY"
}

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
# jq (lib/tools.txt): everything here needs it, and not every runner has it.
if ! command -v jq >/dev/null 2>&1 && [[ -z ${CI_STEPS_NO_JQ_FETCH:-} ]]; then tool_install jq; fi
