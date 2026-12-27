#!/usr/bin/env bash
# GitVersion (lib/tools.txt: a self-contained build, no .NET SDK needed) on the repository in the working directory,
# as gittools/actions/gitversion/execute ran it: every variable becomes a step output and an environment variable
# for later steps, as name (semVer) and as GitVersion_Name (GitVersion_SemVer).
# Env: GITVERSION_VERSION, CONFIG, DISABLE (auto, true or false).
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"

disable=${DISABLE:-auto}
if [[ $disable == auto ]]; then
  if [[ -n $(git remote) ]]; then disable=false; else disable=true; echo "::notice::no git remote: GitVersion normalization disabled"; fi
fi
[[ $disable =~ ^(true|false)$ ]] || die "disable-normalization must be auto, true or false"
[[ $(git rev-parse --is-shallow-repository) != true ]] \
  || die "the repository is shallow: GitVersion needs its history and tags (actions/checkout with fetch-depth: 0)"

tool_fetch gitversion "${GITVERSION_VERSION:-}"
out=$(mktemp "$(state_dir)/gitversion.XXXXXX")
trap 'rm -f "$out"' EXIT
args=("$(pwd)" --output file --output-file "$out" --log-file console --verbosity normal)
[[ $disable != true ]] || args+=(--no-normalize)
if [[ -n ${CONFIG:-} ]]; then
  [[ -f $CONFIG ]] || die "GitVersion configuration file not found at $CONFIG"
  args+=(--config "$CONFIG")
fi
# .NET needs ICU for culture data unless told to do without (minimal images such as Alpine lack it).
if [[ $(uname -s) == Linux && -z ${DOTNET_SYSTEM_GLOBALIZATION_INVARIANT:-} ]]; then
  icu=false
  for f in /usr/lib/libicuuc.so* /usr/lib/*/libicuuc.so* /usr/lib64/libicuuc.so* /lib/*/libicuuc.so*; do [[ ! -e $f ]] || icu=true; done
  if [[ $icu == false ]]; then export DOTNET_SYSTEM_GLOBALIZATION_INVARIANT=1; fi
fi
GITVERSION_TELEMETRY_OPTOUT=true DOTNET_CLI_TELEMETRY_OPTOUT=1 "$TOOL_BIN" "${args[@]}" || die "GitVersion failed"
jq -e 'type == "object" and has("SemVer")' "$out" >/dev/null || die "GitVersion wrote no variables"

# NAME<<DELIM lines, as the runner reads them; values are strings, null becomes empty.
delim="ci_steps_$(head -c 16 /dev/urandom | od -An -tx1 | tr -d ' \n')"
lines=$(jq -r --arg d "$delim" 'to_entries[] | select(.key | test("^[A-Za-z][A-Za-z0-9]*$"))
  | (.value | if . == null then "" else tostring end) as $v
  | ((.key[0:1] | ascii_downcase) + .key[1:]), ("GitVersion_" + .key)
  | "\(.)<<\($d)\n\($v)\n\($d)"' "$out")
printf '%s\n' "$lines" >>"${GITHUB_OUTPUT:?}"
printf '%s\n' "$lines" >>"${GITHUB_ENV:?}"
echo "GitVersion $TOOL_VERSION: $(jq -r .FullSemVer "$out")"
