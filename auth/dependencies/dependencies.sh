#!/usr/bin/env bash
# What a job needs to install private dependencies: SSH keys (auth/ssh), variables, files. Nothing given = nothing done.
# Env: PRIVATE_KEY, KNOWN_HOSTS, GITHUB_TOKEN (auth/ssh), DEPENDENCIES_ENV (NAME=value lines), FILES (path=base64
# lines), WORKDIR, DOCKER_BUILD (true: variables become files for BuildKit secrets).
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/common.sh"
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
PRIVATE_KEY=${PRIVATE_KEY:-} FILES=${FILES:-}  # bash 5 stops at ${X//a/} of an unset X, bash 3.2 doesn't

if [[ -n ${PRIVATE_KEY//[[:space:]]/} ]]; then
  "$here/../ssh/ssh.sh"
  echo "ssh=default" >>"$GITHUB_OUTPUT"
fi

# plain NAME VALUE: no secret, so it isn't masked. The runner replaces a masked value wherever it stands, and drops every job
# output that has it: with "acme" masked, bundle-id com.acme.shop never reaches the next job.
plain() {
  case $1 in  # Go's own, by name: GOOGLE_API_KEY and GORELEASER_KEY are secrets
    GOPRIVATE|GOPROXY|GONOPROXY|GOSUMDB|GONOSUMDB|GOINSECURE|GOFLAGS|GOVCS|GOTOOLCHAIN) [[ $2 != *@* ]] && return ;;
    *[Uu]ser|*USER|*[Uu]ser[Nn]ame|*USERNAME) [[ $2 != *:* && ${#2} -lt 30 ]] && return ;;  # longer, or a:b, may hold a token
  esac
  [[ $2 =~ ^(true|false|[0-9]{1,5})$ ]]  # a long number may be a password
}
# parts VALUE: the secrets inside a value, which some tools print alone: a long token, the password of user:password, of a
# URL or of Username=x;Password=y.
# In a URL without credentials and in Username=, long names are usual (acme-engineering-platform): only with a digit, as
# the token in a URL's path has.
parts() {
  local url='[A-Za-z][A-Za-z0-9+.-]*://[^@;[:space:]]+(;|[[:space:]]|$)' user='([Uu]ser([Nn]ame)?|[Uu]id)=[^;&[:space:]]*'
  {
    sed -E "s#$url# #g; s#$user# #g" <<<"$1" | grep -oE '[A-Za-z0-9_-]{20,}'
    grep -oE "$url|$user" <<<"$1" | grep -oE '[A-Za-z0-9_-]{20,}' | grep '[0-9]'
    sed -nE 's/^[^:/ ]+:([^/ ][^ ]*)$/\1/p; s#^.*://[^:/@ ]*:([^@/ ]+)@.*$#\1#p' <<<"$1"
    grep -oiE '(password|token|secret)=[^;&[:space:]]+' <<<"$1" | sed 's/^[^=]*=//'
  } | awk 'length($0) >= 6 && !seen[$0]++' || true
}

n=0 mounts=''
while IFS= read -r line; do
  line=${line%$'\r'}
  [[ -n ${line//[[:space:]]/} && $line != '#'* ]] || continue
  n=$((n + 1))
  # The line itself stays out of the message: it may be a token.
  [[ $line =~ ^([A-Za-z_][A-Za-z0-9_]*)=(.+)$ ]] || die "dependencies-env: entry $n isn't NAME=value (a name has letters, digits and _ only)"
  name=${BASH_REMATCH[1]} value=${BASH_REMATCH[2]}
  secret=true
  if plain "$name" "$value"; then secret=false; else mask "$value"$'\n'"$(parts "$value")"; fi
  if [[ ${DOCKER_BUILD:-} == true ]]; then
    d=$(state_dir)/build-secrets
    (umask 077 && mkdir -p "$d" && printf '%s' "$value" >"$d/$name")
    mounts+="$name=$d/$name"$'\n'
  elif [[ $secret == true ]]; then export_secret "$name" "$value"
  else export_var "$name" "$value"; fi
  echo "Variable $name"
done <<<"${DEPENDENCIES_ENV:-}"
if [[ -n $mounts ]]; then
  { echo 'secret-files<<CI_STEPS_EOF'; printf '%s' "$mounts"; echo CI_STEPS_EOF; } >>"$GITHUB_OUTPUT"
fi

[[ -n ${FILES//[[:space:]]/} ]] || exit 0
cd "${WORKDIR:-.}"
n=0
while IFS= read -r line; do
  line=${line%$'\r'}
  [[ -n ${line//[[:space:]]/} && $line != '#'* ]] || continue
  n=$((n + 1))
  [[ $line =~ ^([^=]+)=([A-Za-z0-9+/]+=*)$ ]] || die "files: entry $n isn't path=base64 (base64 on one line: base64 <file | tr -d '\\n')"
  path=${BASH_REMATCH[1]} data=${BASH_REMATCH[2]}
  name='[A-Za-z0-9_./@+-]'  # spaces only inside: ios/My App/GoogleService-Info.plist
  [[ $path =~ ^$name([A-Za-z0-9_./@+\ -]*$name)?$ ]] || die "files: the path of entry $n has a character other than letters, digits, spaces and _ . / @ + -"
  case /$path/ in
    //* | */../* | */.git/*) die "files: '$path' must be a path inside the project" ;;
  esac
  # A link in the repository could lead the file out of it, or over another one.
  p=$path
  while [[ $p != . ]]; do [[ ! -L $p ]] || die "files: '$path' goes through a symbolic link"; p=$(dirname "$p"); done
  mkdir -p "$(dirname "$path")"
  (umask 077 && base64 -d <<<"$data" >"$path") 2>/dev/null || die "files: '$path' has no valid base64"
  printf '%s\n' "$PWD/$path" >>"$(state_dir)/written-files"
  echo "File $path ($(wc -c <"$path" | tr -d ' ') bytes)"
done <<<"$FILES"
