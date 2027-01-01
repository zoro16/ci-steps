# shellcheck shell=bash
# Shared helpers for the mobile actions (Android, iOS). Source after common.sh. bash 3.2 compatible: GitHub's macOS
# runners only have /bin/bash 3.2 (no mapfile, no ${x,,}, no associative arrays).

# mobile_framework: the hybrid framework of the project in the current directory.
#   flutter | capacitor (Ionic) | cordova | expo | react-native | native (a plain Gradle / Xcode project)
mobile_framework() {
  if [[ -f pubspec.yaml ]] && grep -qE '^[[:space:]]+sdk:[[:space:]]*flutter' pubspec.yaml; then echo flutter; return; fi
  if [[ -f package.json ]]; then
    local deps
    deps=$(jq -r '((.dependencies // {}) + (.devDependencies // {})) | keys[]' package.json) || die "can't read package.json"
    if grep -qx '@capacitor/core' <<<"$deps"; then echo capacitor; return; fi
    if [[ -f config.xml ]] && grep -qE '^cordova(-android|-ios)?$' <<<"$deps"; then echo cordova; return; fi
    if grep -qx expo <<<"$deps"; then echo expo; return; fi
    if grep -qx react-native <<<"$deps"; then echo react-native; return; fi
  fi
  echo native
}

# mobile_check_framework NAME: die unless NAME is a known framework.
mobile_check_framework() {
  case $1 in flutter|capacitor|cordova|expo|react-native|native) ;;
    *) die "framework must be auto, flutter, capacitor, cordova, expo, react-native or native, got '$1'" ;;
  esac
}

# android_dir FRAMEWORK / ios_dir FRAMEWORK: where the framework keeps the native project, relative to the app root.
android_dir() {
  case $1 in
    cordova) echo platforms/android ;;
    native) if [[ -f settings.gradle || -f settings.gradle.kts ]]; then echo .; else echo android; fi ;;
    *) echo android ;;
  esac
}
ios_dir() {
  case $1 in
    capacitor) echo ios/App ;;
    cordova) echo platforms/ios ;;
    native) if ls ./*.xcodeproj >/dev/null 2>&1 || ls ./*.xcworkspace >/dev/null 2>&1; then echo .; else echo ios; fi ;;
    *) echo ios ;;
  esac
}

# web_build COMMAND: build the web assets a Capacitor / Cordova app ships (COMMAND, else the build script if any).
web_build() {
  if [[ -n $1 ]]; then echo "+ $1"; bash -euo pipefail -c "$1"
  elif jq -e '.scripts.build' package.json >/dev/null 2>&1; then echo "+ npm run build"; npm run build
  fi
}

# own_npx TOOL PACKAGE ARGS: npx with the version of TOOL the project depends on. `cordova create` and `cap` guides install
# the tool globally, where no runner has it: say so, instead of npx's "canceled due to missing packages".
own_npx() {
  local tool=$1 package=$2 out; shift 2
  out=$(npx --no-install "$tool" --version 2>&1) || {  # the tool may be there and stop at the project's config: show why
    echo "$out"
    [[ ! -e node_modules/.bin/$tool ]] || die "$tool --version failed (its message is above)"
    die "$tool is not among the project's dependencies: add it (npm install --save-dev $package) and commit package.json and the lockfile"
  }
  echo "+ npx $tool $*"
  npx --no-install "$tool" "$@"
}

# has_project PLATFORM DIR: DIR holds a Gradle or an Xcode project.
has_project() {
  if [[ $1 == android ]]; then compgen -G "$2/*.gradle*" >/dev/null || [[ -f $2/gradlew ]]
  else compgen -G "$2/*.xcodeproj" >/dev/null; fi
}

# mobile_prepare PLATFORM FRAMEWORK WEB_BUILD: make the native project for PLATFORM (android | ios) buildable. Needs the
# JS dependencies installed (setup/node) or, for Flutter, the Flutter SDK. npx --no-install: the project's own version of
# the tool, or an error, never whatever the registry has today.
mobile_prepare() {
  local platform=$1 framework=$2 dir
  if [[ $platform == android ]]; then dir=$(android_dir "$framework"); else dir=$(ios_dir "$framework"); fi
  # A project that is generated (not committed) isn't generated into a directory that exists: Expo isn't asked to, and
  # Cordova takes the platform for one it has added.
  if [[ $framework == expo || $framework == cordova ]] && [[ -d $dir ]] && ! has_project "$platform" "$dir"; then
    die "$dir exists but has no $platform project in it, so $framework wouldn't generate one. Did build-files put a file there? Put it beside package.json and name it in the app's config (Expo: android.googleServicesFile, ios.googleServicesFile; Cordova: <resource-file>)."
  fi
  case $framework in
    capacitor) web_build "$3"; own_npx cap @capacitor/cli sync "$platform" ;;
    cordova) web_build "$3"; own_npx cordova cordova prepare "$platform" ;;
    expo)
      if [[ ! -d $platform ]]; then
        echo "+ npx expo prebuild --platform $platform --no-install"; npx --no-install expo prebuild --platform "$platform" --no-install
      fi ;;
    flutter)
      # Writes android/local.properties (flutter.sdk) and the iOS Generated.xcconfig the native builds read.
      if [[ $platform == android ]]; then flutter build apk --config-only >/dev/null; else flutter build ios --config-only --no-codesign >/dev/null; fi ;;
  esac
  [[ -d $dir ]] || die "no $platform project at $(pwd)/$dir (framework $framework)"
  # CocoaPods: Capacitor's sync and Flutter's build install pods themselves.
  if [[ $platform == ios && -f $dir/Podfile && $framework != capacitor ]]; then
    if [[ -f Gemfile ]] && grep -q cocoapods Gemfile; then (cd "$dir" && echo "+ bundle exec pod install" && bundle exec pod install)
    elif [[ -f $dir/Gemfile ]] && grep -q cocoapods "$dir/Gemfile"; then (cd "$dir" && echo "+ bundle exec pod install" && bundle exec pod install)
    else (cd "$dir" && echo "+ pod install" && pod install); fi
  fi
}

# marketing_version SEMVER: the X.Y.Z the stores show (App Store versions must be numeric; Play shows versionName).
# 1.4.0-5 (a CD build on main) -> 1.4.0, so the build production promotes already carries the released version.
marketing_version() {
  [[ $1 =~ ^([0-9]+\.[0-9]+\.[0-9]+)([-+].*)?$ ]] || die "not a semver: '$1'"
  echo "${BASH_REMATCH[1]}"
}

# build_number GIVEN OFFSET: GIVEN if set, else the number of commits up to HEAD plus OFFSET. On main every commit
# raises it, so each CD build gets a higher versionCode / CFBundleVersion than the last; production finds the build
# for its source tree from the same count (see mobile-release.yml). Needs the full history.
build_number() {
  local n
  [[ ${2:-0} =~ ^[0-9]+$ ]] || die "build-number-offset must be a number, got '$2'"
  if [[ -n $1 ]]; then
    [[ $1 =~ ^[0-9]+$ ]] || die "build-number must be a positive integer, got '$1'"
    echo "$1"; return
  fi
  [[ $(git rev-parse --is-shallow-repository 2>/dev/null) == false ]] \
    || die "the build number counts commits: check out with fetch-depth 0, or set build-number"
  n=$(git rev-list --count HEAD)
  echo $((n + ${2:-0}))
}

# capitalize WORD (bash 3.2 has no ${x^})
capitalize() { printf '%s%s' "$(tr '[:lower:]' '[:upper:]' <<<"${1:0:1}")" "${1:1}"; }

# gradle DIR ARGS...: the project's wrapper in DIR, else gradle on PATH, with ci-steps' init script (versions, lint SARIF).
gradle_run() {
  local dir=$1; shift
  local init; init=$(cd "$(dirname "${BASH_SOURCE[0]}")/../build/android" && pwd)/ci-steps.gradle
  local g
  if [[ -x $dir/gradlew ]]; then g=./gradlew
  elif [[ -f $dir/gradlew ]]; then chmod +x "$dir/gradlew"; g=./gradlew
  elif command -v gradle >/dev/null; then g=gradle
  else die "no Gradle wrapper in $dir and no gradle on PATH"; fi
  echo "+ $g --init-script ci-steps.gradle $*"
  (cd "$dir" && "$g" --init-script "$init" --no-daemon --console=plain "$@")
}

# bundletool ARGS...: Google's bundletool (lib/tools.txt: checksum-verified, cached). Needs java.
bundletool() {
  if [[ -z ${BUNDLETOOL_JAR:-} ]]; then tool_fetch bundletool >&2 && BUNDLETOOL_JAR=$TOOL_BIN; fi
  java -jar "$BUNDLETOOL_JAR" "$@"
}

# build_tool NAME: the newest build-tools copy of NAME (aapt2, zipalign, apksigner) in ANDROID_HOME.
build_tool() {
  local sdk=${ANDROID_HOME:-${ANDROID_SDK_ROOT:-}} t=''
  [[ -n $sdk ]] || die "ANDROID_HOME is not set: run setup/android first"
  # The newest stable build-tools; a preview (36.1.0-rc1) only when there is nothing else.
  t=$(find "$sdk/build-tools" -mindepth 2 -maxdepth 2 -name "$1" 2>/dev/null | version_sort | grep -vE '/[0-9.]+-[a-z]+[0-9]*/[^/]+$' | tail -1)
  [[ -n $t ]] || t=$(find "$sdk/build-tools" -mindepth 2 -maxdepth 2 -name "$1" 2>/dev/null | version_sort | tail -1)
  [[ -n $t ]] || die "no $1 in $sdk/build-tools: add build-tools;<version> to setup/android's packages"
  echo "$t"
}

# android_version FILE: "versionCode versionName applicationId" of an .aab or .apk.
android_version() {
  local f=$1 code name id badging
  case $f in
    *.aab)
      code=$(bundletool dump manifest --bundle "$f" --xpath /manifest/@android:versionCode) || return 1
      name=$(bundletool dump manifest --bundle "$f" --xpath /manifest/@android:versionName) || return 1
      id=$(bundletool dump manifest --bundle "$f" --xpath /manifest/@package) || return 1 ;;
    *.apk)
      badging=$("$(build_tool aapt2)" dump badging "$f") || return 1
      code=$(sed -nE "1s/.* versionCode='([0-9]+)'.*/\1/p" <<<"$badging")
      name=$(sed -nE "1s/.* versionName='([^']*)'.*/\1/p" <<<"$badging")
      id=$(sed -nE "1s/^package: name='([^']+)'.*/\1/p" <<<"$badging") ;;
    *) die "not an .aab or .apk: $f" ;;
  esac
  echo "$code $name $id"
}
