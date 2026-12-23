#!/usr/bin/env bash
# xcodebuild test on a simulator. bash 3.2 (macOS runners).
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/common.sh"
# shellcheck source=lib/mobile.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/mobile.sh"
# shellcheck source=lib/ios.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/ios.sh"
[[ $(uname -s) == Darwin ]] || die "iOS tests need a macOS runner"
cd "${WORKING_DIRECTORY:-.}"
framework=${FRAMEWORK:-auto}
[[ $framework == auto ]] && framework=$(mobile_framework)
mobile_check_framework "$framework"
mobile_prepare ios "$framework" ''
dir=$(ios_dir "$framework")
container=$(ios_container "$dir")
kind=$(sed -n 1p <<<"$container") name=$(sed -n 2p <<<"$container")
scheme=$(ios_scheme "$dir" "$kind" "$name")
dest=${DESTINATION:-}
if [[ -z $dest ]]; then
  id=$(xcrun simctl list devices available -j | jq -r '[.devices | to_entries[] | select(.key | test("iOS"))
    | .key as $rt | .value[] | select(.name | startswith("iPhone")) | {rt: $rt, udid}] | sort_by(.rt) | last | .udid // empty')
  [[ -n $id ]] || die "no iPhone simulator available: set destination"
  dest="id=$id"
fi
extra=()
[[ -n ${XCODEBUILD_ARGS:-} ]] && read -ra extra <<<"$XCODEBUILD_ARGS"
echo "+ xcodebuild test $kind $name -scheme $scheme -destination $dest"
cd "$dir"
run_logged xcodebuild test "$kind" "$name" -scheme "$scheme" -destination "$dest" CODE_SIGNING_ALLOWED=NO ${extra[@]+"${extra[@]}"}
