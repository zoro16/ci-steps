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

n=0 mounts=''
while IFS= read -r line; do
  line=${line%$'\r'}
  [[ -n ${line//[[:space:]]/} && $line != '#'* ]] || continue
  n=$((n + 1))
  # The line itself stays out of the message: it may be a token.
  [[ $line =~ ^([A-Za-z_][A-Za-z0-9_]*)=(.+)$ ]] || die "dependencies-env: entry $n isn't NAME=value"
  name=${BASH_REMATCH[1]} value=${BASH_REMATCH[2]}
  # A token inside a value (user:token, Username=x;Password=token) is printed alone by some tools.
  mask "$(grep -oE '[A-Za-z0-9_-]{20,}' <<<"$value" || true)"
  if [[ ${DOCKER_BUILD:-} == true ]]; then
    mask "$value"
    d=$(state_dir)/build-secrets
    (umask 077 && mkdir -p "$d" && printf '%s' "$value" >"$d/$name")
    mounts+="$name=$d/$name"$'\n'
  else
    export_secret "$name" "$value"
  fi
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
  [[ $line =~ ^([A-Za-z0-9_./@+-]+)=([A-Za-z0-9+/]+=*)$ ]] || die "files: entry $n isn't path=base64 (base64 on one line: base64 <file | tr -d '\\n')"
  path=${BASH_REMATCH[1]} data=${BASH_REMATCH[2]}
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
