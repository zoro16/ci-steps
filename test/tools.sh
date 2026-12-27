#!/usr/bin/env bash
# lib/tools.txt, the tools ci-steps downloads:
#   test/tools.sh                       every line is well formed, and every pinned SHA-256 is what the vendor publishes
#   test/tools.sh print NAME VERSION    sum lines for NAME VERSION on each platform, for a bump
#   test/tools.sh install [NAME...]     tool_fetch each tool (default: all) for this platform: the URL and the archive
#                                       member are right, and the result is an executable
# GH_TOKEN (optional) authenticates the GitHub API calls for github: checksums.
# shellcheck disable=SC2094 # lib/tools.txt is only read
set -euo pipefail
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
table=$root/lib/tools.txt
RUNNER_TEMP=$(mktemp -d)
export RUNNER_TEMP
trap 'rm -rf "$RUNNER_TEMP"' EXIT
# shellcheck source=lib/common.sh
source "$root/lib/common.sh"
platforms="linux-amd64 linux-arm64 darwin-amd64 darwin-arm64"
# platforms_of NAME: the platforms NAME is built for (a {musl:...} URL adds musl Linux; a URL without a platform
# placeholder is one download for all: "any").
platforms_of() {
  local url
  read -r _ _ _ url _ <<<"$(tool_line "$1")"
  case $url in
    *'{musl:'*) echo "$platforms linux-musl-amd64 linux-musl-arm64" ;;
    *'{os'* | *'{arch'* | *'{platform:'*) echo "$platforms" ;;
    *) echo any ;;
  esac
}

if [[ -n ${GH_TOKEN:-} ]]; then
  # With a token, GitHub's API allows more than 60 requests an hour. It goes to api.github.com only, never to a
  # vendor's checksum URL.
  hdr=$RUNNER_TEMP/gh-header
  (umask 077 && printf 'Authorization: Bearer %s\n' "$GH_TOKEN" >"$hdr")
  curl() {
    local a
    for a in "$@"; do case $a in https://api.github.com/*) command curl -H "@$hdr" "$@"; return ;; esac; done
    command curl "$@"
  }
fi

tool_line() { awk -v n="$1" '$1 == "tool" && $2 == n' "$table"; }
# published NAME VERSION PLATFORM: the vendor's SHA-256 for that download, else empty.
published() {
  local name=$1 version=$2 os=${3%-*} a=${3##*-} url sums
  read -r _ _ _ url _ sums <<<"$(tool_line "$name")"
  url=$(tool_expand "$url" "$version" "$os" "$a")
  [[ $sums != - ]] || return 0
  (tool_published_sum "$(tool_expand "$sums" "$version" "$os" "$a" "$url")" "${url##*/}" "$version" "$url") || true
}

case ${1:-check} in
  print)
    name=${2:?test/tools.sh print NAME VERSION} version=${3:?test/tools.sh print NAME VERSION}
    [[ -n $(tool_line "$name") ]] || die "no tool $name in lib/tools.txt"
    for p in $(platforms_of "$name"); do
      sum=$(published "$name" "$version" "$p")
      if [[ -z $sum ]]; then
        read -r _ _ _ url _ _ <<<"$(tool_line "$name")"
        url=$(tool_expand "$url" "$version" "${p%-*}" "${p##*-}")
        # No published checksum: hash the download (trust on first use: check the release by other means).
        if command curl -fsSL --retry 3 -o "$RUNNER_TEMP/dl" "$url" 2>/dev/null; then
          sum=$(sha256_of "$RUNNER_TEMP/dl")
          echo "# $p: from the download, $name publishes no checksum for it"
        else
          echo "# $p: no download at $url"
          continue
        fi
      fi
      echo "sum $name $version $p $sum"
    done
    ;;
  install)
    shift
    names=("$@")
    if [[ ${#names[@]} == 0 ]]; then while IFS= read -r n; do names+=("$n"); done < <(awk '$1 == "tool" { print $2 }' "$table"); fi
    fails=0
    for n in "${names[@]}"; do
      if (tool_fetch "$n" && [[ -x $TOOL_BIN && -s $TOOL_BIN ]] && echo "ok: $n: $TOOL_BIN") 2>&1; then :; else
        echo "FAIL: $n"; fails=$((fails + 1)); fi
    done
    [[ $fails == 0 ]] || { echo "$fails tool(s) failed"; exit 1; }
    ;;
  check)
    fails=0 n=0
    bad() { echo "FAIL: $*"; fails=$((fails + 1)); }
    tools=$(awk '$1 == "tool" { print $2 }' "$table")
    [[ -z $(sort <<<"$tools" | uniq -d) ]] || bad "a tool is listed twice: $(sort <<<"$tools" | uniq -d | tr '\n' ' ')"
    while read -r kind name f3 f4 f5 f6 rest; do
      case $kind in
        '' | '#'*) continue ;;
        tool)
          [[ -n $f6 && -z $rest ]] || { bad "tool $name: needs NAME DEFAULT URL MEMBER CHECKSUMS"; continue; }
          [[ $f4 == https://* ]] || bad "tool $name: the URL must be https"
          [[ $f6 == - || $f6 == github:*/* || $f6 == https://* || $f6 == '{url}'* ]] || bad "tool $name: bad CHECKSUMS '$f6'"
          for p in $(platforms_of "$name"); do (tool_expand "$f4" "$f3" "${p%-*}" "${p##*-}" >/dev/null) || bad "tool $name: bad URL template"; done
          [[ -n $(awk -v n="$name" -v v="$f3" '$1 == "sum" && $2 == n && $3 == v' "$table") || $f6 != - ]] \
            || bad "tool $name: publishes no checksums, so its default version needs sum lines"
          ;;
        sum)
          n=$((n + 1))
          line=$(tool_line "$name")
          [[ -n $line ]] || { bad "sum $name: no tool line"; continue; }
          read -r _ _ default _ <<<"$line"
          [[ $f3 == "$default" ]] || bad "sum $name $f3: pin only the default version ($default)"
          [[ " $(platforms_of "$name") " == *" $f4 "* ]] || bad "sum $name: unknown platform '$f4'"
          [[ $f5 =~ ^[0-9a-f]{64}$ && -z $f6 ]] || { bad "sum $name $f3 $f4: not a SHA-256"; continue; }
          [[ $(awk -v n="$name" -v v="$f3" -v p="$f4" '$1 == "sum" && $2 == n && $3 == v && $4 == p' "$table" | wc -l | tr -d ' ') == 1 ]] \
            || bad "sum $name $f3 $f4: listed twice"
          pub=$(published "$name" "$f3" "$f4")
          if [[ -z $pub ]]; then echo "note: $name $f3 $f4: the vendor publishes no checksum; pinned as recorded"
          elif [[ $pub != "$f5" ]]; then bad "sum $name $f3 $f4: the vendor publishes $pub"
          fi
          ;;
        *) bad "unknown line kind '$kind'" ;;
      esac
    done <"$table"
    # Ranges, as the vendor actions took them, resolve to the newest pinned version (or fail).
    gv=$(tool_version gitversion) gr=$(tool_version goreleaser)
    for c in "gitversion ${gv%%.*}.x $gv" "gitversion latest $gv" "goreleaser ~>_${gr%%.*} $gr" "goreleaser $gr $gr" \
      "gitversion 1.x -" "gitversion 7..x -" "goreleaser ~>_v999 -"; do
      read -r name spec want <<<"$c"
      spec=${spec//_/ }
      got=$( (tool_resolve "$name" "$spec") 2>/dev/null) || got=-
      [[ $got == "$want" ]] || bad "tool_resolve $name '$spec': $got, expected $want"
    done
    if [[ $fails -gt 0 ]]; then echo "$fails problem(s) in lib/tools.txt"; exit 1; fi
    echo "lib/tools.txt: $(wc -w <<<"$tools" | tr -d ' ') tools, $n pinned checksums, all as the vendors publish them"
    ;;
  *) die "usage: test/tools.sh [check | print NAME VERSION | install [NAME...]]" ;;
esac
