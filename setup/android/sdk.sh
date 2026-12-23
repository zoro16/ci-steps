#!/usr/bin/env bash
# Android SDK: the runner's (ANDROID_HOME), else command-line tools 24.0 installed into the tool cache. Accepts the
# licences (Gradle then installs the platforms and build tools a project declares) and installs PACKAGES.
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/common.sh"
sdk=${ANDROID_HOME:-${ANDROID_SDK_ROOT:-}}
if [[ -z $sdk || ! -d $sdk ]]; then sdk=$(cache_dir android-sdk); fi
[[ $sdk != *$'\n'* ]] || die "SDK path contains a newline"

sdkmanager=''
for d in "$sdk"/cmdline-tools/latest "$sdk"/cmdline-tools/*; do
  if [[ -x $d/bin/sdkmanager ]]; then sdkmanager=$d/bin/sdkmanager; break; fi
done
if [[ -z $sdkmanager ]]; then
  build=17093898  # cmdline-tools 24.0
  case $(uname -s)/$(arch) in
    Linux/*) os=linux sum=c71a5ad028f8cd0ed744b0876beb0007f93d082a7ba3e215685bb2b6420da9d3 ;;
    Darwin/arm64) os=mac_arm64 sum=ad8b5eb52d4c3138caa7cc23533d6ac2fb2768276c4c2ccf903965e89a39bb9a ;;
    Darwin/amd64) os=mac_x86_64 sum=68fff08b9029a454da85def3ecba2063853e59ec68895734ab64bee222d83bda ;;
    *) die "no Android command-line tools for $(uname -s)" ;;
  esac
  zip=$(cache_dir downloads)/commandlinetools-$os-${build}_latest.zip
  fetch "https://dl.google.com/android/repository/commandlinetools-$os-${build}_latest.zip" "$sum" "$zip"
  tmp=$(mktemp -d) && unzip -q "$zip" -d "$tmp"
  mkdir -p "$sdk/cmdline-tools" && rm -rf "$sdk/cmdline-tools/latest" && mv "$tmp/cmdline-tools" "$sdk/cmdline-tools/latest" && rm -rf "$tmp"
  sdkmanager=$sdk/cmdline-tools/latest/bin/sdkmanager
  echo "installed Android command-line tools 24.0 in $sdk"
fi

export ANDROID_HOME=$sdk ANDROID_SDK_ROOT=$sdk
# Since command-line tools 22, sdkmanager is a shim for the Android CLI (bin/android), which collects usage metrics
# unless told --no-metrics, a flag the shim doesn't pass on: call the CLI directly when it is there.
cli=$(dirname "$sdkmanager")/android
pkgs=()
while IFS= read -r p; do [[ -n ${p// } ]] && pkgs+=("$p"); done <<<"${PACKAGES:-}"
if [[ -x $cli ]]; then
  if (( ${#pkgs[@]} > 0 )); then
    echo "+ android sdk install ${pkgs[*]//;//}"
    "$cli" --no-metrics --sdk="$sdk" sdk install "${pkgs[@]//;//}" >/dev/null || die "could not install: ${pkgs[*]}"
  fi
  version=$("$cli" --no-metrics --version 2>/dev/null | grep -E '^[0-9]' | head -1)
else
  # yes(1) dies of SIGPIPE when sdkmanager stops reading: not a failure.
  if ! { set +o pipefail; yes 2>/dev/null | "$sdkmanager" --sdk_root="$sdk" --licenses >/dev/null; s=${PIPESTATUS[1]}; set -o pipefail; (( s == 0 )); }; then
    echo "::warning::could not accept the SDK licences in $sdk (read-only?): Gradle can't install missing SDK packages"
  fi
  if (( ${#pkgs[@]} > 0 )); then
    echo "+ sdkmanager --install ${pkgs[*]}"
    "$sdkmanager" --sdk_root="$sdk" --install "${pkgs[@]}" >/dev/null || die "sdkmanager could not install: ${pkgs[*]}"
  fi
  version="sdkmanager $("$sdkmanager" --sdk_root="$sdk" --version 2>/dev/null | head -1)"
fi

{ echo "ANDROID_HOME=$sdk"; echo "ANDROID_SDK_ROOT=$sdk"; } >>"$GITHUB_ENV"
{ echo "$sdk/platform-tools"; dirname "$sdkmanager"; } >>"$GITHUB_PATH"
echo "android-home=$sdk" >>"$GITHUB_OUTPUT"
echo "Android SDK: $sdk (command-line tools: ${version:-unknown})"
