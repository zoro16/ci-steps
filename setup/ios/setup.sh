#!/usr/bin/env bash
# Select Xcode and install the app's Gemfile (CocoaPods). bash 3.2 (macOS runners).
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/common.sh"
[[ $(uname -s) == Darwin ]] || die "iOS builds need a macOS runner (runs-on: macos-latest)"
if [[ -n ${XCODE_VERSION:-} ]]; then
  [[ $XCODE_VERSION =~ ^[0-9]+(\.[0-9]+)*$ ]] || die "xcode-version must look like 26.4, got '$XCODE_VERSION'"
  app=''
  for a in /Applications/Xcode_"$XCODE_VERSION".app /Applications/Xcode_"$XCODE_VERSION".*.app /Applications/Xcode_"$XCODE_VERSION"_*.app; do
    [[ -d $a ]] && app=$a
  done
  [[ -n $app ]] || die "Xcode $XCODE_VERSION is not installed; this runner has: $(for a in /Applications/Xcode*.app; do printf '%s ' "${a#/Applications/}"; done)"
  sudo xcode-select -s "$app/Contents/Developer" || die "could not select $app"
fi
version=$(xcodebuild -version | sed -n 's/^Xcode //p')
echo "Xcode $version ($(xcode-select -p))"
echo "xcode-version=$version" >>"$GITHUB_OUTPUT"
cd "${WORKING_DIRECTORY:-.}"
for g in Gemfile ios/Gemfile; do
  if [[ -f $g ]] && grep -q cocoapods "$g"; then
    echo "+ bundle install ($g)"
    (
      cd "$(dirname "$g")" && bundle config set --local path vendor/bundle || exit 1
      # The locked versions, when there are some. A lockfile that doesn't fit (written on Linux only, or older than the
      # Gemfile) is said, not refused: such projects built before.
      if [[ -f Gemfile.lock ]]; then
        if BUNDLE_FROZEN=true bundle install --jobs 4; then exit 0; fi
        echo "::warning::$g.lock doesn't fit $g or this platform, so other versions may be installed: run 'bundle lock --add-platform arm64-darwin' and commit the lockfile"
      fi
      bundle install --jobs 4
    ) || die "bundle install failed"
    break
  fi
done
if command -v pod >/dev/null || [[ -f Gemfile || -f ios/Gemfile ]]; then :; else
  echo "::warning::no CocoaPods on this runner and no Gemfile pinning it: projects with a Podfile will fail"
fi
