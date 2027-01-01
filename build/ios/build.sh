#!/usr/bin/env bash
# Archive and export an iOS app with the CI version. bash 3.2 (macOS runners).
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/common.sh"
# shellcheck source=lib/mobile.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/mobile.sh"
# shellcheck source=lib/ios.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/ios.sh"
[[ $(uname -s) == Darwin ]] || die "iOS builds need a macOS runner"
cd "${WORKING_DIRECTORY:-.}"
# Podspec hooks, the web build and Xcode's script phases are other people's code: the signing secrets stay in this script.
# (Not isolation: the same job signs, so the keychain and the key file are there while Xcode runs.)
export -n CERTIFICATE CERTIFICATE_PASSWORD PROFILES API_PRIVATE_KEY
SIGNING=${SIGNING:-manual} CONFIGURATION=${CONFIGURATION:-Release} EXPORT_METHOD=${EXPORT_METHOD:-app-store-connect}
case $SIGNING in manual|automatic|none) ;; *) die "signing must be manual, automatic or none" ;; esac
case $EXPORT_METHOD in app-store-connect|release-testing|enterprise|debugging|app-store|ad-hoc|development) ;;
  *) die "export-method must be app-store-connect, release-testing, enterprise or debugging" ;; esac
[[ $CONFIGURATION =~ ^[A-Za-z0-9_-]+$ ]] || die "configuration: bad name '$CONFIGURATION'"
[[ -z ${TEAM_ID:-} || $TEAM_ID =~ ^[A-Z0-9]{10}$ ]] || die "team-id must be the 10-character team ID"

framework=${FRAMEWORK:-auto}
[[ $framework == auto ]] && framework=$(mobile_framework)
mobile_check_framework "$framework"
build=$(build_number "${BUILD_NUMBER:-}" "${BUILD_NUMBER_OFFSET:-0}")
version=$(marketing_version "${VERSION:?version is required}")
echo "framework: $framework; version $version, build $build, signing $SIGNING"
mobile_prepare ios "$framework" "${WEB_BUILD:-}"
dir=$(ios_dir "$framework")
container=$(ios_container "$dir")
kind=$(sed -n 1p <<<"$container") name=$(sed -n 2p <<<"$container")
scheme=$(ios_scheme "$dir" "$kind" "$name")
echo "$kind $name, scheme $scheme"

state=$(state_dir)/ios && mkdir -p "$state" && chmod 700 "$state"
out=$RUNNER_TEMP/ios-dist && rm -rf "$out" && mkdir -p "$out"
settings=(MARKETING_VERSION="$version" CURRENT_PROJECT_VERSION="$build")
[[ -n ${TEAM_ID:-} ]] && settings+=(DEVELOPMENT_TEAM="$TEAM_ID")
extra=()
[[ -n ${XCODEBUILD_ARGS:-} ]] && read -ra extra <<<"$XCODEBUILD_ARGS"

# Info.plist files with a literal version instead of $(MARKETING_VERSION) / $(CURRENT_PROJECT_VERSION) (older
# templates, Cordova): set it in this checkout, so the build settings above aren't silently ignored.
bs=$(cd "$dir" && xcodebuild -showBuildSettings -json "$kind" "$name" -scheme "$scheme" -configuration "$CONFIGURATION" 2>/dev/null) || die "xcodebuild -showBuildSettings failed for scheme $scheme"
var="\$("  # a build setting reference, $(NAME)
while IFS= read -r plist; do
  [[ -n $plist ]] || continue
  f=$dir/$plist; [[ -f $f ]] || continue
  v=$(plist_get "$f" CFBundleShortVersionString || true) b=$(plist_get "$f" CFBundleVersion || true)
  if [[ -n $v && $v != *"$var"* ]]; then /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $version" "$f"; echo "set CFBundleShortVersionString in $plist"; fi
  if [[ -n $b && $b != *"$var"* ]]; then /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $build" "$f"; echo "set CFBundleVersion in $plist"; fi
done < <(jq -r '.[] | select(.buildSettings.WRAPPER_EXTENSION == "app" or .buildSettings.WRAPPER_EXTENSION == "appex") | .buildSettings.INFOPLIST_FILE // empty' <<<"$bs" | sort -u)

if [[ $SIGNING == none ]]; then
  derived=$state/derived
  (cd "$dir" && xcodebuild build "$kind" "$name" -scheme "$scheme" -configuration "$CONFIGURATION" -sdk iphonesimulator \
    -destination 'generic/platform=iOS Simulator' -derivedDataPath "$derived" CODE_SIGNING_ALLOWED=NO "${settings[@]}" ${extra[@]+"${extra[@]}"}) \
    || die "xcodebuild build failed"
  app=$(find "$derived/Build/Products" -maxdepth 2 -name '*.app' -path "*-iphonesimulator/*" | head -1)
  [[ -n $app ]] || die "no simulator .app built"
  info=$app/Info.plist
  zip=$out/$(basename "$app" .app)-$version-$build-simulator.zip
  (cd "$(dirname "$app")" && ditto -c -k --keepParent "$(basename "$app")" "$zip")
  echo "app=$zip" >>"$GITHUB_OUTPUT"
else
  sign_args=() export_args=()
  if [[ $SIGNING == manual ]]; then
    [[ -n ${CERTIFICATE:-} && -n ${PROFILES:-} ]] || die "signing manual needs certificate and provisioning-profiles"
    # A keychain of its own, first in the search list, deleted by cleanup.sh.
    kc=$state/signing.keychain-db kcpw=$(openssl rand -hex 24)
    mask "$kcpw"
    security list-keychains -d user | sed -E 's/^[[:space:]]*"(.*)"$/\1/' >"$state/keychains"
    { security create-keychain -p "$kcpw" "$kc" && security set-keychain-settings -lut 21600 "$kc" && security unlock-keychain -p "$kcpw" "$kc"; } \
      || die "could not create the signing keychain"
    echo "$kc" >"$state/keychain"
    base64 -D <<<"$CERTIFICATE" >"$state/cert.p12" 2>/dev/null || base64 -d <<<"$CERTIFICATE" >"$state/cert.p12" || die "certificate is not base64"
    security import "$state/cert.p12" -k "$kc" -P "${CERTIFICATE_PASSWORD:-}" -T /usr/bin/codesign -T /usr/bin/security >/dev/null \
      || die "could not import the certificate (wrong certificate-password?)"
    rm -f "$state/cert.p12"
    security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$kcpw" "$kc" >/dev/null || die "could not unlock the key for codesign"
    # shellcheck disable=SC2046 # one keychain path per line, none with spaces on runners
    security list-keychains -d user -s "$kc" $(cat "$state/keychains") || die "could not add the signing keychain to the search list"
    identity=$(security find-identity -v -p codesigning "$kc" | sed -nE 's/^ *[0-9]+\) [0-9A-F]{40} "(.*)"$/\1/p' | head -1)
    [[ -n $identity ]] || die "the certificate has no usable signing identity (expired, or no private key in the .p12?)"
    echo "signing identity: $identity"
    profiles_dict=''
    : >"$state/profiles"
    while IFS= read -r p; do
      [[ -n ${p// } ]] || continue
      f=$state/profile.mobileprovision
      base64 -D <<<"$p" >"$f" 2>/dev/null || base64 -d <<<"$p" >"$f" || die "a provisioning profile is not base64"
      profile_plist "$f" >"$state/profile.plist" || die "a provisioning profile can't be decoded"
      uuid=$(plist_get "$state/profile.plist" UUID) pname=$(plist_get "$state/profile.plist" Name)
      appid=$(plist_get "$state/profile.plist" Entitlements:application-identifier)
      prefix=$(plist_get "$state/profile.plist" ApplicationIdentifierPrefix:0)
      [[ -n $uuid && -n $appid ]] || die "a provisioning profile has no UUID / application-identifier"
      for d in "$HOME/Library/MobileDevice/Provisioning Profiles" "$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles"; do
        mkdir -p "$d" && cp "$f" "$d/$uuid.mobileprovision" && echo "$d/$uuid.mobileprovision" >>"$state/profiles"
      done
      bundle=${appid#"$prefix".}
      profiles_dict+="<key>$bundle</key><string>$pname</string>"
      echo "provisioning profile '$pname' for $bundle"
    done <<<"$PROFILES"
    export_plist="<key>signingStyle</key><string>manual</string><key>provisioningProfiles</key><dict>$profiles_dict</dict>"
    sign_args=(OTHER_CODE_SIGN_FLAGS="--keychain $kc")
  else
    [[ -n ${API_KEY_ID:-} && -n ${API_ISSUER_ID:-} && -n ${API_PRIVATE_KEY:-} ]] || die "signing automatic needs api-key-id, api-issuer-id and api-private-key"
    keyfile=$state/AuthKey_$API_KEY_ID.p8
    printf '%s\n' "$API_PRIVATE_KEY" >"$keyfile" && chmod 600 "$keyfile"
    sign_args=(-allowProvisioningUpdates -authenticationKeyPath "$keyfile" -authenticationKeyID "$API_KEY_ID" -authenticationKeyIssuerID "$API_ISSUER_ID")
    export_args=("${sign_args[@]}")
    export_plist="<key>signingStyle</key><string>automatic</string>"
  fi
  archive=$state/app.xcarchive
  (cd "$dir" && xcodebuild archive "$kind" "$name" -scheme "$scheme" -configuration "$CONFIGURATION" -destination 'generic/platform=iOS' \
    -archivePath "$archive" "${settings[@]}" ${sign_args[@]+"${sign_args[@]}"} ${extra[@]+"${extra[@]}"}) || die "xcodebuild archive failed"
  app=$(find "$archive/Products/Applications" -maxdepth 1 -name '*.app' | head -1)
  [[ -n $app ]] || die "the archive has no app"
  info=$app/Info.plist
  team=${TEAM_ID:-$(jq -r '[.[] | .buildSettings.DEVELOPMENT_TEAM // empty][0] // empty' <<<"$bs")}
  cat >"$state/ExportOptions.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>method</key><string>$EXPORT_METHOD</string>
${team:+<key>teamID</key><string>$team</string>}
<key>uploadSymbols</key><true/>
<key>manageAppVersionAndBuildNumber</key><false/>
$export_plist
</dict></plist>
PLIST
  xcodebuild -exportArchive -archivePath "$archive" -exportPath "$state/export" -exportOptionsPlist "$state/ExportOptions.plist" \
    ${export_args[@]+"${export_args[@]}"} || die "xcodebuild -exportArchive failed"
  ipa=$(find "$state/export" -maxdepth 1 -name '*.ipa' | head -1)
  [[ -n $ipa ]] || die "export wrote no .ipa"
fi

got_version=$(plist_get "$info" CFBundleShortVersionString) got_build=$(plist_get "$info" CFBundleVersion) bundle_id=$(plist_get "$info" CFBundleIdentifier)
[[ $got_version == "$version" && $got_build == "$build" ]] \
  || die "the app has version $got_version ($got_build), not $version ($build): check that Info.plist uses \$(MARKETING_VERSION) and \$(CURRENT_PROJECT_VERSION)"
if [[ -n ${ipa:-} ]]; then
  dest=$out/$bundle_id-$version-$build.ipa
  cp "$ipa" "$dest" && echo "ipa=$dest" >>"$GITHUB_OUTPUT"
  # For crash reporters other than Apple's. A framework built without debug information has none.
  if [[ -n $(find "$archive/dSYMs" -name '*.dSYM' -maxdepth 1 2>/dev/null | head -1) ]]; then
    ditto -c -k --keepParent "$archive/dSYMs" "$out/$bundle_id-$version-$build.dSYMs.zip" && echo "dsyms=$out/$bundle_id-$version-$build.dSYMs.zip" >>"$GITHUB_OUTPUT"
  fi
  echo "built $dest"
fi
{ echo "version=$version"; echo "build-number=$build"; echo "bundle-id=$bundle_id"; echo "framework=$framework"; } >>"$GITHUB_OUTPUT"
{ echo "### iOS build"; echo; echo "| App | Version | Build | Framework | Signing |"; echo "|---|---|---|---|---|"
  echo "| \`$bundle_id\` | $version | $build | $framework | $SIGNING${SIGNING:+ ($EXPORT_METHOD)} |"; } >>"$GITHUB_STEP_SUMMARY"
