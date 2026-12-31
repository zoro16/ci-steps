#!/usr/bin/env bash
# Build the Android app: prepare the native project for the framework, run Gradle with ci-steps.gradle (versionCode /
# versionName from CI), and check the outputs carry them. Outputs go to RUNNER_TEMP/android-dist.
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/common.sh"
# shellcheck source=lib/mobile.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/mobile.sh"
cd "${WORKING_DIRECTORY:-.}"
FLAVOR=${FLAVOR:-} MODULE=${MODULE:-app} BUILD_TYPE=${BUILD_TYPE:-release} FORMAT=${FORMAT:-aab}

framework=${FRAMEWORK:-auto}
[[ $framework == auto ]] && framework=$(mobile_framework)
mobile_check_framework "$framework"
[[ $MODULE =~ ^[A-Za-z0-9_.-]+$ ]] || die "module must be a Gradle project name, got '$MODULE'"
[[ $BUILD_TYPE =~ ^[A-Za-z0-9]+$ ]] || die "build-type must be letters and digits, got '$BUILD_TYPE'"
[[ -z $FLAVOR || $FLAVOR =~ ^[A-Za-z0-9]+$ ]] || die "flavor must be letters and digits, got '$FLAVOR'"
code=$(build_number "${BUILD_NUMBER:-}" "${BUILD_NUMBER_OFFSET:-0}")
(( code >= 1 && code <= 2100000000 )) || die "versionCode must be 1 to 2100000000, got $code"
name=${VERSION_NAME:-$(marketing_version "$VERSION")}

tasks=() kinds=()
variant=$(if [[ -n $FLAVOR ]]; then echo "$FLAVOR$(capitalize "$BUILD_TYPE")"; else echo "$BUILD_TYPE"; fi)
for f in ${FORMAT//,/ }; do
  case $f in
    aab) kinds+=(aab); tasks+=(":$MODULE:bundle$(capitalize "$variant")") ;;
    apk) kinds+=(apk); tasks+=(":$MODULE:assemble$(capitalize "$variant")") ;;
    *) die "format must be aab, apk or aab,apk, got '$f'" ;;
  esac
done
(( ${#tasks[@]} > 0 )) || die "format is empty"

echo "framework: $framework; versionName $name, versionCode $code"
mobile_prepare android "$framework" "${WEB_BUILD:-}"
dir=$(android_dir "$framework")
read -ra extra <<<"${GRADLE_ARGS:-}"
mark=$(mktemp) && sleep 1
CI_STEPS_VERSION_CODE=$code CI_STEPS_VERSION_NAME=$name gradle_run "$dir" "${tasks[@]}" ${extra[@]+"${extra[@]}"}

out=$RUNNER_TEMP/android-dist && rm -rf "$out" && mkdir -p "$out"
outputs=$dir/$MODULE/build/outputs
# built KIND: the files this build wrote (not what an earlier one left behind). Gradle puts a bundle in
# bundle/huaweiRelease/ and an APK in apk/huawei/release/. Without a flavor, assembleRelease builds every flavor's APK.
built() {
  local path="$outputs/bundle/$variant/*.aab"
  if [[ $1 == apk && -n $FLAVOR ]]; then path="$outputs/apk/$FLAVOR/$BUILD_TYPE/*.apk"
  elif [[ $1 == apk ]]; then path="$outputs/apk*/$BUILD_TYPE/*.apk"; fi
  find "$outputs" -path "$path" -newer "$mark" -not -name '*-unaligned*' 2>/dev/null | sort || true
}
files=''
for kind in "${kinds[@]}"; do
  found=$(built "$kind")
  [[ -n $found ]] || die "Gradle wrote no .$kind for variant $variant under $outputs"
  f=$(sed -n '/universal/{p;q;}' <<<"$found"); f=${f:-${found%%$'\n'*}}
  if [[ $found == *$'\n'* ]]; then
    others=''; while IFS= read -r x; do [[ $x == "$f" ]] || others+=" ${x##*/}"; done <<<"$found"
    echo "::warning::Gradle wrote several .$kind files, only ${f##*/} is used, not$others: set flavor, or turn ABI splits off or universalApk on"
  fi
  v=$(android_version "$f") || die "can't read the manifest of $f"
  read -r got_code got_name id <<<"$v"
  [[ $got_code == "$code" && $got_name == "$name" ]] \
    || die "$f has versionCode $got_code / versionName $got_name, not $code / $name: is versionCode set in a way the init script can't override (e.g. an afterEvaluate block)?"
  dest=$out/$id-$name-$code${FLAVOR:+-$FLAVOR}.$kind
  cp "$f" "$dest" && files+=" $(basename "$dest")"
  echo "$kind=$dest" >>"$GITHUB_OUTPUT"
  echo "built $dest ($id $name, versionCode $code)"
done
{ echo "version-code=$code"; echo "version-name=$name"; echo "application-id=$id"; echo "framework=$framework"; } >>"$GITHUB_OUTPUT"
{ echo "### Android build"; echo; echo "| App | versionName | versionCode | Framework | Files |"; echo "|---|---|---|---|---|"
  echo "| \`$id\` | $name | $code | $framework | ${files# } |"; } >>"$GITHUB_STEP_SUMMARY"
