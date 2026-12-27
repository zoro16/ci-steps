# shellcheck shell=bash
# iOS helpers (build/ios, unit-test/ios). Source after common.sh and mobile.sh. bash 3.2.

# ios_container DIR: "-workspace X.xcworkspace" or "-project X.xcodeproj" (one word each, newline-separated) in DIR.
ios_container() {
  local w p
  w=$(find "$1" -maxdepth 1 -name '*.xcworkspace' -not -name 'project.xcworkspace' | head -1)
  if [[ -n $w ]]; then printf '%s\n%s\n' -workspace "$(basename "$w")"; return; fi
  p=$(find "$1" -maxdepth 1 -name '*.xcodeproj' | head -1)
  [[ -n $p ]] || die "no .xcworkspace or .xcodeproj in $1"
  printf '%s\n%s\n' -project "$(basename "$p")"
}

# ios_scheme DIR KIND NAME: SCHEME if set, else the scheme named like the container, else the only non-Pods scheme.
ios_scheme() {
  local dir=$1 kind=$2 name=$3 base list
  if [[ -n ${SCHEME:-} ]]; then echo "$SCHEME"; return; fi
  base=${name%.*}
  list=$(cd "$dir" && xcodebuild -list -json "$kind" "$name" 2>/dev/null | jq -r '(.workspace // .project).schemes[]?' | grep -vE '^Pods-|^React|^RCT|^Yoga|^hermes|^FBReact' || true)
  if grep -qx "$base" <<<"$list"; then echo "$base"; return; fi
  [[ $(grep -c . <<<"$list") == 1 ]] || die "set scheme: $name has these schemes: $(paste -sd, - <<<"$list")"
  echo "$list"
}

# plist_get FILE KEY
plist_get() { /usr/libexec/PlistBuddy -c "Print :$2" "$1" 2>/dev/null; }

# profile_plist FILE: the decoded plist of a .mobileprovision (to stdout).
profile_plist() { security cms -D -i "$1" 2>/dev/null; }
