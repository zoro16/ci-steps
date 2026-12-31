#!/usr/bin/env bash
# Install a system image, create an AVD, boot it headless, run COMMAND, stop the emulator.
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/common.sh"
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
[[ ${API_LEVEL:=35} =~ ^[0-9]+$ ]] || die "api-level must be a number"
[[ ${TARGET:=google_apis} =~ ^[a-z_]+$ ]] || die "target: bad name '$TARGET'"
[[ ${DEVICE:=pixel_7} =~ ^[A-Za-z0-9_.-]+$ ]] || die "device: bad name '$DEVICE'"
[[ ${BOOT_TIMEOUT:=600} =~ ^[0-9]+$ ]] || die "boot-timeout must be seconds"
[[ -n ${COMMAND:-} ]] || die "command is required"
case $(uname -s)/$(arch) in
  Linux/amd64) abi=x86_64 ;;
  Linux/arm64) abi=arm64-v8a ;;
  Darwin/arm64) abi=arm64-v8a ;;
  Darwin/amd64) abi=x86_64 ;;
  *) die "no emulator for $(uname -s)/$(arch)" ;;
esac
if [[ $(uname -s) == Linux ]]; then
  if [[ -e /dev/kvm && ! -w /dev/kvm ]]; then
    # GitHub's Linux runners have KVM, readable only by group kvm until this rule.
    echo 'KERNEL=="kvm", GROUP="kvm", MODE="0666", OPTIONS+="static_node=kvm"' | sudo tee /etc/udev/rules.d/99-ci-steps-kvm.rules >/dev/null \
      && sudo udevadm control --reload-rules && sudo udevadm trigger --name-match=kvm || true
  fi
  [[ -w /dev/kvm ]] || echo "::warning::no usable /dev/kvm: the emulator runs without acceleration (very slow); use a larger runner or self-hosted runner with KVM"
fi

image="system-images;android-$API_LEVEL;$TARGET;$abi"
PACKAGES=$(printf '%s\n' emulator platform-tools "$image") GITHUB_OUTPUT=/dev/null "$here/../../setup/android/sdk.sh"
sdk=${ANDROID_HOME:-$(sed -n 's/^ANDROID_HOME=//p' "$GITHUB_ENV" | tail -1)}
export ANDROID_HOME=$sdk ANDROID_SDK_ROOT=$sdk ANDROID_AVD_HOME=$RUNNER_TEMP/avd PATH=$sdk/platform-tools:$sdk/emulator:$PATH
avdmanager=$(find "$sdk/cmdline-tools" -path '*/bin/avdmanager' | head -1)
[[ -n $avdmanager ]] || die "no avdmanager in $sdk/cmdline-tools"
mkdir -p "$ANDROID_AVD_HOME"
echo no | "$avdmanager" create avd --force -n ci-steps -k "$image" -d "$DEVICE" >/dev/null || die "could not create the AVD ($image, $DEVICE)"

log=$RUNNER_TEMP/ci-steps-emulator.log
emulator -avd ci-steps -no-window -no-audio -no-boot-anim -no-snapshot -gpu swiftshader_indirect -camera-back none >"$log" 2>&1 &
emu=$!
# shellcheck disable=SC2329 # the EXIT trap calls it
stop_emulator() {
  adb -s emulator-5554 emu kill >/dev/null 2>&1 || true
  sleep 3; kill "$emu" 2>/dev/null || true
}
trap stop_emulator EXIT
adb start-server >/dev/null
deadline=$(( $(date +%s) + BOOT_TIMEOUT ))
until [[ $(adb -s emulator-5554 shell getprop sys.boot_completed 2>/dev/null | tr -d '\r') == 1 ]]; do
  kill -0 "$emu" 2>/dev/null || { tail -20 "$log"; die "the emulator exited while booting"; }
  (( $(date +%s) < deadline )) || { tail -20 "$log"; die "the emulator did not boot in ${BOOT_TIMEOUT}s"; }
  sleep 5
done
adb -s emulator-5554 shell input keyevent 82 >/dev/null 2>&1 || true  # unlock
for s in window_animation_scale transition_animation_scale animator_duration_scale; do
  adb -s emulator-5554 shell settings put global "$s" 0 >/dev/null 2>&1 || true
done
echo "emulator booted: $image ($DEVICE)"
cd "${WORKING_DIRECTORY:-.}"
echo "+ $COMMAND"
status=0
logged bash -euo pipefail -c "$COMMAND" || status=$?  # ends with COMMAND, also when Metro still runs in the background
exit "$status"
