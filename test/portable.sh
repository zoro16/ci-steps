#!/usr/bin/env bash
# Every script must run on bash 3.2 (macOS /bin/bash) with BSD (macOS) or BusyBox (Alpine) tools, not only on bash 5
# with GNU tools. This fails on the bash 4+ features and GNU-only options in the table below, and on a script that
# doesn't parse with this bash, in the tracked *.sh files, deploy/gce/agent/ci-steps-agent and the run: scripts of
# action.yml and workflow files. Each finding is printed as file:line: rule: hint.
# A line opts out with a trailing comment "# portable: <reason>" (it only ever runs on GNU/Linux, say). Comment lines
# are not checked.
# Env: PORTABLE_SKIP (space-separated files or directories not to check), PORTABLE_BASH (the bash for the parse
# check; default: the one running this).
# shellcheck disable=SC2016 # the rules and hints are literal text
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d) && trap 'rm -rf "$tmp"' EXIT
sep=$(printf '\037')
: >"$tmp/rules"

# rule NAME ERE HINT [UNLESS]: a line of code matching ERE, and not UNLESS, is a finding. Each line is matched with a
# space added at both ends and its tabs as spaces. \< and \> stand for the edge of a command name: no letter, digit,
# _ . $ or - next to it (\< allows / before it, so /usr/bin/sed counts).
rule() { printf '%s\037%s\037%s\037%s\n' "$1" "$2" "${4:-}" "$3" >>"$tmp/rules"; }

# bash 4 and later
rule mapfile '\<(mapfile|readarray)\>' 'bash 4: arr=(); while IFS= read -r l; do arr+=("$l"); done < <(cmd)'
rule assoc-array '\<(declare|local|typeset)( +-[a-zA-Z]+)* +-[a-zA-Z]*A' 'bash 4: use a newline-separated list (grep -qxF) or parallel arrays'
rule declare-g '\<(declare|typeset)( +-[a-zA-Z]+)* +-[a-zA-Z]*g' 'bash 4.2: assign the global without declare'
rule nameref '\<(declare|local|typeset)( +-[a-zA-Z]+)* +-[a-zA-Z]*n' 'bash 4.3: pass the name and use printf -v or eval'
rule case-attribute '\<(declare|local|typeset)( +-[a-zA-Z]+)* +-[a-zA-Z]*[lu]' "bash 4: use tr '[:upper:]' '[:lower:]'"
rule case-modify '\$\{([A-Za-z_][A-Za-z0-9_]*|[0-9]+|[@*])(\[[^]]*\])?(\^|,)' "bash 4: \${v,,} \${v^^}: use tr '[:upper:]' '[:lower:]'"
rule transform '\$\{([A-Za-z_][A-Za-z0-9_]*|[0-9]+|[@*])(\[[^]]*\])?@[A-Za-z]\}' 'bash 4.4: ${v@Q} and the like: use printf %q'
rule append-both '&>>' 'bash 4: use >>file 2>&1'
rule pipe-both '[^[|]\|&' 'bash 4: use 2>&1 |'
rule coproc '\<coproc\>' 'bash 4: use a named pipe or a background job'
rule shopt '\<shopt +-[su]( +[a-z_0-9]+)* +(globstar|lastpipe|inherit_errexit|autocd|checkjobs|dirspell|direxpand|globasciiranges|localvar_inherit|localvar_unset|assoc_expand_once|patsub_replacement|compat[0-9]+)\>' 'bash 4+ shell option (globstar: use find)'
rule test-v '(\[\[?|\<test|&&|\|\|) +(! +)?-v ' 'bash 4.2: use [[ -n ${v+x} ]]'
rule wait-n '\<wait( +-[a-zA-Z]+)* +-[a-zA-Z]*[nfp]' 'bash 4.3+: wait for each pid'
rule negative-index '\$\{[#!]?[A-Za-z_][A-Za-z0-9_]*\[ *-[0-9]|[ ;(][A-Za-z_][A-Za-z0-9_]*\[-[0-9]+\]\+?=|\<unset +.?[A-Za-z_][A-Za-z0-9_]*\[-' 'bash 4.3: use ${a[${#a[@]}-1]}'
rule negative-length '\$\{[A-Za-z_][A-Za-z0-9_]*(\[[^]]*\])?:([0-9$][^}:]*| +-?[0-9]+): *-' 'bash 4.2: use ${v:0:${#v}-N}'
rule bash4-variable '\$\{?(EPOCHSECONDS|EPOCHREALTIME|BASHPID|SRANDOM|BASH_ARGV0)\>' 'bash 4+: use $(date +%s), $$ or $RANDOM'
rule case-fallthrough ';;?& ' 'bash 4: ;& and ;;& in case: repeat the commands or use if'
rule printf-time '%\([^)]*\)T' 'bash 4.2: use date'
rule brace-range '\{-?0[0-9]+\.\.-?[0-9]+\}|\{-?[0-9]+\.\.-?0[0-9]+\}|\{-?[0-9]+\.\.-?[0-9]+\.\.-?[0-9]+\}|\{[a-zA-Z]\.\.[a-zA-Z]\.\.-?[0-9]+\}' 'bash 4: zero-padded or stepped {a..b}: use seq or printf %02d'
rule read-option '\<read( +-[a-zA-Z]+)* +-[a-zA-Z]*t *[0-9]*\.[0-9]|\<read( +-[a-zA-Z]+)* +-[a-zA-Z]*[Ni]' 'bash 4: read -t takes whole seconds in bash 3.2, and -N, -i are new'
rule fd-variable '[^$A-Za-z0-9_]\{[A-Za-z_][A-Za-z0-9_]*\}[<>]' 'bash 4.1: exec {fd}>file: use a fixed descriptor (exec 3>file)'
rule unicode-escape "\\\$'[^']*\\\\[uU][0-9a-fA-F]|\\<printf +'[^']*\\\\u[0-9a-fA-F]" "bash 4.2: \\u escapes: write the UTF-8 bytes (\$'\\xe2\\x9c\\x93')"
rule local-dash '\<local +- ' 'bash 4.4: save and restore the options with set +o'

# GNU-only commands and options (missing or different on macOS or in BusyBox)
rule sed-i '\<sed( +[^ |;&]+)* +(-[a-zA-Z]*i|--in-place)' 'sed -i differs on GNU, BSD and BusyBox: rewrite FILE sed ... (lib/common.sh)'
rule bre-escape '\<(sed|grep)\>[^;&]*\\[+?|]' 'GNU BRE \+ \? \|: use -E with + ? |' '\<sed( +[^ |;&]+)* +-[a-zA-Z]*[Er]|\<grep( +[^ |;&]+)* +-[a-zA-Z]*[EF]|\<[ef]grep\>'
rule grep-P '\<grep( +[^ |;&]+)* +(-[a-zA-Z]*P|--perl-regexp)' 'grep -P is GNU only: use grep -E, sed -E or jq'
rule grep-include '\<grep( +[^ |;&]+)* +--(include|exclude)=' "BusyBox grep has no --include: find ... -name '*.x' -exec grep ... {} +"
rule base64-gnu '\<base64( +[^ |;&]+)* +(-[a-zA-Z]*w|--[a-z])' "GNU only: base64 | tr -d '\\n' to encode, base64 -d to decode"
rule date-gnu '\<date( +[^ |;&]+)* +(-[a-zA-Z]*[dr]|--[a-z])' "date -d/-r/--date differ on GNU, BSD and BusyBox: jq -n 'now | todate', \"\$t\" | fromdateiso8601"
rule date-nanoseconds '\<date( +[^ |;&]+)* +[^ ]*%[0-9]*N' 'date %N is GNU only (BSD prints N): use python3 or whole seconds'
rule stat '\<stat( +[^ |;&]+)* +(-[a-zA-Z]*[cf]|--[a-z])' 'stat options differ (GNU -c, BSD -f): use wc -c, ls, find or test -nt'
rule find-printf '\<find [^|;&]*-f?printf ' 'find -printf is GNU only: use -exec or -print and sed'
rule xargs-r '\<xargs( +-[^ |;&]+)* +(-[a-zA-Z0-9]*r|--no-run-if-empty)' 'xargs -r: skip empty input yourself (or read in a while loop)'
rule sort-V '\<sort( +-[^ |;&]+)* +(-[a-zA-Z]*V|--version-sort)' 'sort -V is not in BusyBox: version_sort (lib/common.sh)'
rule timeout '\<timeout +(-[^ ]+ +([A-Z]+ +)?)*[0-9.]+[smhd]? +[^ ]' 'no timeout(1) on older macOS: run it in the background and kill it after the deadline'
rule tac '\<tac\>' "tac is GNU only: awk '{l[NR] = \$0} END {for (i = NR; i; i--) print l[i]}'"
rule truncate '\<truncate +-' 'truncate is not on macOS: : >file'
rule readlink-f '\<readlink( +-[^ |;&]+)* +(-[a-zA-Z]*[fem]|--canonicalize)' 'readlink -f is not on older macOS: (cd "$(dirname "$f")" && pwd -P)'
rule realpath-option '\<realpath( +[^ |;&]+)* +-' 'realpath options are GNU only: (cd "$d" && pwd -P), or ${path#"$dir"/}'
rule nproc '\<nproc\>' 'nproc is not on macOS: getconf _NPROCESSORS_ONLN'
rule cp-gnu '\<cp( +[^ |;&]+)* +--[a-z]' 'GNU cp long options (--parents, --archive, ...): use cp -R/-p, or tar'
rule tar-gnu '\<tar [^|;&]*--(wildcards|no-wildcards|transform|xform)\>' 'GNU tar only: list the members, or use find'
rule du-b '\<du( +-[^ |;&]+)* +(-[a-zA-Z]*b|--bytes|--apparent-size)' 'du -b is GNU only: wc -c <file'
rule mktemp-gnu '\<mktemp( +[^ |;&]+)* +--[a-z]' 'GNU mktemp long options: mktemp -d, or a template ("$dir/x.XXXXXX")'
rule sed-0-address '\<sed\>[^|;&]*[ '"'"'"]0,[/\\]' 'the 0,/re/ address is GNU sed only: use awk'
rule sed-hex-escape '\<(sed|grep)\>[^|;&]*\\x[0-9a-fA-F]' "\\xHH is GNU only (not BusyBox sed or grep): \$'\\033' in bash"
rule head-negative '\<head( +-[^ |;&]+)* +-[nc] *-[0-9]' 'head -n -N is GNU only: use sed or awk'
rule gawk '\<(gensub|systime|asorti?)\(|PROCINFO\[|\<IGNORECASE\>|\<gawk\>|\<awk\>.*\<strftime\(' 'gawk only (not in mawk, BSD or BusyBox awk)'
rule echo-e '\<echo +-[a-zA-Z]*e[a-zA-Z]* ' 'use printf (echo -e prints -e under sh and xpg_echo)'
rule checksum-long '\<(sha(1|224|256|384|512)?sum|md5sum)( +[^ |;&]+)* +--[a-z]' 'BusyBox checksum tools have no long options: sha256sum -c - >/dev/null'

# The files: tracked scripts, and the YAML files whose run: scripts are checked.
skips=()
read -r -d '' -a skips <<<"${PORTABLE_SKIP:-}" || true
skipped() {
  local p
  for p in ${skips[@]+"${skips[@]}"}; do [[ $1 == "$p" || $1 == "${p%/}"/* ]] && return 0; done
  return 1
}
scripts=() yamls=() skip_list=()
while IFS= read -r f; do
  [[ -f $f ]] || continue
  if skipped "$f"; then skip_list+=("$f"); continue; fi
  case $f in *.yml) yamls+=("$f") ;; *) scripts+=("$f") ;; esac
done < <(git ls-files --cached --others --exclude-standard -- '*.sh' deploy/gce/agent/ci-steps-agent '*/action.yml' '.github/workflows/*.yml' 'examples/*.yml' 'test/workflows/*.yml')

# $tmp/lines: file SEP line SEP text, for each line of the scripts and of the run: scripts in the YAML files. Each
# literal-block or single-quoted run: script is also written to $tmp/run/N for the parse check, listed in
# $tmp/run/index as N SEP file SEP the YAML line of its first line.
mkdir "$tmp/run" && : >"$tmp/run/index" && : >"$tmp/lines"
(( ${#scripts[@]} == 0 )) || awk -v sep="$sep" '{ print FILENAME sep FNR sep $0 }' "${scripts[@]}" >>"$tmp/lines"
(( ${#yamls[@]} == 0 )) || awk -v sep="$sep" -v dir="$tmp/run" '
  BEGIN { index_file = dir "/index" }
  function start(first) { n++; out = dir "/" n; print n sep FILENAME sep first >index_file }
  function stop() { if (out != "") close(out); out = "" }
  FNR == 1 { stop(); block = 0 }
  {
    line = $0; gsub(/\t/, " ", line)
    if (block) {
      if (line ~ /^ *$/) { if (out != "") print "" >out; next }
      match(line, /^ */)
      if (RLENGTH > indent) {
        if (strip < 0) strip = RLENGTH
        print FILENAME sep FNR sep $0
        if (out != "") print substr($0, strip + 1) >out
        next
      }
      block = 0; stop()
    }
    if (!match(line, /^ *(- +)?run: */)) next
    rest = substr($0, RLENGTH + 1); match(line, /^ *(- +)?/); indent = RLENGTH
    if (rest ~ /^[|>]/) {
      block = 1; strip = -1
      if (rest ~ /^[|]/) start(FNR + 1)
    } else if (rest != "") {
      print FILENAME sep FNR sep rest
      if (rest ~ /^'\''.*'\'' *$/) {
        sub(/ *$/, "", rest); rest = substr(rest, 2, length(rest) - 2); gsub(/'\'\''/, "'\''", rest)
        start(FNR); print rest >out; stop()
      } else if (rest !~ /^"/) { start(FNR); print rest >out; stop() }
    }
  }' "${yamls[@]}" >>"$tmp/lines"

# The rules over the lines, past comments and opted-out lines.
awk -v sep="$sep" -v self=test/portable.sh '
  BEGIN { FS = sep }
  # code: the line without a trailing comment (a # that starts a word outside quotes).
  function code(s,   i, c, q, prev) {
    q = ""; prev = " "
    for (i = 1; i <= length(s); i++) {
      c = substr(s, i, 1)
      if (q == "") {
        if (c == "#" && index(" ;&|()", prev)) return substr(s, 1, i - 1)
        if (c == "\\") { i++; prev = "x"; continue }
        if (c == "'\''" || c == "\"") q = c
      } else if (q == "\"") {
        if (c == "\\") { i++; continue }
        if (c == "\"") q = ""
      } else if (c == "'\''") q = ""
      prev = c
    }
    return s
  }
  NR == FNR {
    name[++n] = $1; re[n] = $2; unless[n] = $3; hint[n] = $4
    for (k = 2; k <= 3; k++) {
      r = (k == 2) ? re[n] : unless[n]
      gsub(/\\</, "[^A-Za-z0-9_.$-]", r); gsub(/\\>/, "[^A-Za-z0-9_-]", r)
      if (k == 2) re[n] = r; else unless[n] = r
    }
    next
  }
  {
    text = substr($0, length($1) + length($2) + 3)
    if (text ~ /^[ \t]*(#|$)/ || text ~ /#[ \t]*portable:[ \t]*[^ \t]/) next
    t = code(text); gsub(/\t/, " ", t)
    if ($1 == self && t ~ /^ *rule /) next  # the table above
    t = " " t " "
    for (i = 1; i <= n; i++)
      if (t ~ re[i] && (unless[i] == "" || t !~ unless[i])) print $1 ":" $2 ": " name[i] ": " hint[i]
  }' "$tmp/rules" "$tmp/lines" >"$tmp/found"

# The parse check, with the bash that is to run them.
bash_n=${PORTABLE_BASH:-$BASH}
syntax() {  # FILE LABEL FIRST: bash -n FILE; errors as LABEL:line
  "$bash_n" -n "$1" 2>"$tmp/err" && return 0
  sed -n 's/^.*: line \([0-9][0-9]*\): \([^`].*\)$/\1 \2/p' "$tmp/err" | while read -r l msg; do
    echo "$2:$(($3 + l - 1)): syntax: $msg (bash $("$bash_n" -c 'echo "${BASH_VERSION%%(*}"'))"
  done
}
for f in ${scripts[@]+"${scripts[@]}"}; do syntax "$f" "$f" 1 >>"$tmp/found"; done
while IFS="$sep" read -r i f first; do syntax "$tmp/run/$i" "$f" "$first" >>"$tmp/found"; done <"$tmp/run/index"

cat "$tmp/found"
n=$(awk 'END { print NR }' "$tmp/found")
runs=$(awk 'END { print NR }' "$tmp/run/index")
echo "${#scripts[@]} scripts and $runs run: scripts in ${#yamls[@]} YAML files checked, $n finding(s)"
if (( ${#skip_list[@]} )); then echo "not checked (PORTABLE_SKIP): ${skip_list[*]}"; fi
(( n == 0 ))
