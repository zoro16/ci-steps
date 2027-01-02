#!/usr/bin/env bash
# App Store Connect API: upload an .ipa (Build Uploads API or altool) or submit a processed build for review.
# bash 3.2 compatible (macOS runners).
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/common.sh"
# shellcheck source=lib/store.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/store.sh"
api=${API_URL:-https://api.appstoreconnect.apple.com}; api=${api%/}
POLL=${CI_STEPS_POLL_SECONDS:-30}
[[ ${MODE:-} == upload || ${MODE:-} == submit ]] || die "mode must be upload or submit"
[[ ${BUNDLE_ID:-} =~ ^[A-Za-z0-9.-]+$ ]] || die "bundle-id is not a bundle identifier: '${BUNDLE_ID:-}'"
[[ ${VERSION:-} =~ ^[0-9]+(\.[0-9]+){0,2}$ ]] || die "version must be X.Y.Z (CFBundleShortVersionString), got '${VERSION:-}'"
[[ ${BUILD_NUMBER:-} =~ ^[0-9]+(\.[0-9]+){0,2}$ ]] || die "build-number must be numeric (CFBundleVersion), got '${BUILD_NUMBER:-}'"
[[ ${KEY_ID:-} =~ ^[A-Z0-9]{6,20}$ ]] || die "key-id is not an App Store Connect key ID"
[[ ${ISSUER_ID:-} =~ ^[0-9a-fA-F-]{36}$ ]] || die "issuer-id is not a UUID"
[[ ${TIMEOUT:=3600} =~ ^[0-9]+$ ]] || die "timeout must be seconds"
case ${ENCRYPTION:-} in ''|true|false) ;; *) die "uses-non-exempt-encryption must be true, false or empty" ;; esac
deadline=$(( $(date +%s) + TIMEOUT ))
key=$(key_file "$PRIVATE_KEY")
trap 'rm -f "$key"' EXIT

# A token lasts at most 20 minutes: make a new one when it is 15 old (processing waits run longer).
token_at=0
auth() {
  local now; now=$(date +%s)
  (( now - token_at < 900 )) && return 0
  local t
  t=$(jwt ES256 "$key" "{\"alg\":\"ES256\",\"kid\":\"$KEY_ID\",\"typ\":\"JWT\"}" \
    "$(jq -cn --arg iss "$ISSUER_ID" --argjson now "$now" '{iss: $iss, iat: $now, exp: ($now + 1200), aud: "appstoreconnect-v1"}')") \
    || die "could not sign the App Store Connect token (is private-key the .p8 key?)"
  mask "$t"
  API_HEADERS=("Authorization: Bearer $t") token_at=$now
}
asc() { auth; api "$@"; }
q() { jq -rn --arg v "$1" '$v | @uri'; }

asc GET "$api/v1/apps?filter%5BbundleId%5D=$(q "$BUNDLE_ID")&limit=200" || die "find the app: $(api_error)"
app=$(jq -r --arg b "$BUNDLE_ID" '.data[]? | select(.attributes.bundleId == $b) | .id' <<<"$API_BODY" | head -1)
[[ -n $app ]] || die "no app with bundle ID $BUNDLE_ID in App Store Connect (or the key's role can't see it)"
echo "app-id=$app" >>"$GITHUB_OUTPUT"

# find_build: sets build / build_state for VERSION (BUILD_NUMBER); empty when App Store Connect doesn't list it yet.
find_build() {
  asc GET "$api/v1/builds?filter%5Bapp%5D=$app&filter%5Bversion%5D=$(q "$BUILD_NUMBER")&filter%5BpreReleaseVersion.version%5D=$(q "$VERSION")&filter%5BpreReleaseVersion.platform%5D=IOS&limit=1" \
    || die "find build $VERSION ($BUILD_NUMBER): $(api_error)"
  build=$(jq -r '.data[0].id // empty' <<<"$API_BODY") build_state=$(jq -r '.data[0].attributes.processingState // empty' <<<"$API_BODY")
}
# wait_valid [present]: wait until the build is VALID; with present, fail at once if App Store Connect doesn't list it.
wait_valid() {
  while :; do
    find_build
    if [[ ${1:-} == present && -z $build ]]; then
      die "App Store Connect has no build $VERSION ($BUILD_NUMBER) of $BUNDLE_ID: CD uploads it (release/app-store mode upload) - was it built from this source tree?"
    fi
    case $build_state in
      VALID) echo "build $VERSION ($BUILD_NUMBER) is processed"; return 0 ;;
      FAILED|INVALID) die "App Store Connect rejected build $VERSION ($BUILD_NUMBER): $build_state - see the email Apple sent" ;;
    esac
    (( $(date +%s) < deadline )) || die "build $VERSION ($BUILD_NUMBER) not processed after ${TIMEOUT}s (state: ${build_state:-not listed yet})"
    echo "waiting for App Store Connect to process $VERSION ($BUILD_NUMBER): ${build_state:-not listed yet}"
    sleep "$POLL"
  done
}

if [[ $MODE == upload ]]; then
  did='uploaded to TestFlight'
  [[ -f ${FILE:-} && $FILE == *.ipa ]] || die "mode upload needs file, a .ipa"
  find_build
  case $build_state in FAILED|INVALID)
    die "App Store Connect rejected build $VERSION ($BUILD_NUMBER) before: $build_state - see the email Apple sent. It takes no second upload with the same number: raise build-number." ;;
  esac
  if [[ -n $build ]]; then
    did='was in App Store Connect already: nothing was uploaded'
    echo "::warning::App Store Connect already has build $VERSION ($BUILD_NUMBER), so nothing was uploaded. After a re-run of the same commit that is the same app; otherwise raise build-number (build-number-offset in mobile.yml)."
  elif [[ ${UPLOADER:-api} == altool ]]; then
    command -v xcrun >/dev/null || die "uploader altool needs macOS (xcrun)"
    keys=$(mktemp -d "$(state_dir)/asc.XXXXXX") && cp "$key" "$keys/AuthKey_$KEY_ID.p8"
    trap 'rm -f "$key"; rm -rf "$keys"' EXIT
    API_PRIVATE_KEYS_DIR=$keys xcrun altool --upload-package "$FILE" --platform ios --api-key "$KEY_ID" --api-issuer "$ISSUER_ID" \
      || die "altool could not upload $FILE"
  else
    body=$(jq -cn --arg v "$VERSION" --arg b "$BUILD_NUMBER" --arg app "$app" '{data: {type: "buildUploads",
      attributes: {cfBundleShortVersionString: $v, cfBundleVersion: $b, platform: "IOS"},
      relationships: {app: {data: {type: "apps", id: $app}}}}}')
    asc POST "$api/v1/buildUploads" "$body" || die "start the upload: $(api_error)"
    upload=$(jq -er .data.id <<<"$API_BODY") || die "no buildUpload id"
    size=$(file_size "$FILE") sha=$(file_sha256 "$FILE")
    body=$(jq -cn --arg n "$(basename "$FILE")" --argjson s "$size" --arg u "$upload" '{data: {type: "buildUploadFiles",
      attributes: {fileName: $n, fileSize: $s, uti: "com.apple.ipa", assetType: "ASSET"},
      relationships: {buildUpload: {data: {type: "buildUploads", id: $u}}}}}')
    asc POST "$api/v1/buildUploadFiles" "$body" || die "reserve the file: $(api_error)"
    file_id=$(jq -er .data.id <<<"$API_BODY") || die "no buildUploadFile id"
    ops=$(jq -c '.data.attributes.uploadOperations // []' <<<"$API_BODY")
    n=$(jq length <<<"$ops")
    (( n > 0 )) || die "App Store Connect sent no upload operations"
    echo "uploading $(basename "$FILE") ($size bytes) in $n part(s)"
    part=$(mktemp "$(state_dir)/part.XXXXXX")
    i=0
    while (( i < n )); do
      op=$(jq -c ".[$i]" <<<"$ops")
      offset=$(jq -r '.offset // 0' <<<"$op") length=$(jq -r .length <<<"$op") method=$(jq -r '.method // "PUT"' <<<"$op") url=$(jq -r .url <<<"$op")
      # head stops reading at length: tail's SIGPIPE is expected, so check the part's size instead of its status.
      { tail -c +"$((offset + 1))" "$FILE" || true; } | head -c "$length" >"$part"
      [[ $(file_size "$part") == "$length" ]] || die "could not cut part $((i + 1)) (bytes $offset+$length) of $FILE"
      hs=()
      while IFS= read -r h; do [[ -n $h ]] && hs+=(-H "$h"); done < <(jq -r '.requestHeaders // [] | .[] | "\(.name): \(.value)"' <<<"$op")
      status=$(curl -sS -o /dev/null -w '%{http_code}' --retry 3 -X "$method" ${hs[@]+"${hs[@]}"} --data-binary "@$part" "$url") || die "upload part $((i + 1)) failed"
      [[ $status =~ ^2 ]] || die "upload part $((i + 1)): HTTP $status"
      i=$((i + 1))
    done
    rm -f "$part"
    body=$(jq -cn --arg id "$file_id" --arg h "$sha" '{data: {type: "buildUploadFiles", id: $id,
      attributes: {uploaded: true, sourceFileChecksums: {file: {algorithm: "SHA_256", hash: $h}}}}}')
    asc PATCH "$api/v1/buildUploadFiles/$file_id" "$body" || die "finish the upload: $(api_error)"
    while :; do
      asc GET "$api/v1/buildUploads/$upload" || die "upload state: $(api_error)"
      state=$(jq -r '.data.attributes.state.state // .data.attributes.state // empty' <<<"$API_BODY")
      case $state in
        COMPLETE) break ;;
        FAILED) die "App Store Connect refused the upload: $(jq -r '[.data.attributes.state.errors[]? | "\(.code): \(.description)"] | join("; ")' <<<"$API_BODY")" ;;
      esac
      (( $(date +%s) < deadline )) || die "upload not accepted after ${TIMEOUT}s (state $state)"
      sleep "$POLL"
    done
    echo "uploaded $VERSION ($BUILD_NUMBER) to App Store Connect"
  fi
  if [[ ${WAIT:-false} == true || -n ${TESTFLIGHT_GROUPS:-} || -n ${ENCRYPTION:-} ]]; then
    wait_valid
    echo "build-id=$build" >>"$GITHUB_OUTPUT"
    if [[ -n ${ENCRYPTION:-} ]]; then
      asc PATCH "$api/v1/builds/$build" "$(jq -cn --arg id "$build" --argjson e "$ENCRYPTION" '{data: {type: "builds", id: $id, attributes: {usesNonExemptEncryption: $e}}}')" \
        || die "set export compliance: $(api_error)"
    fi
    if [[ -n ${TESTFLIGHT_GROUPS:-} ]]; then
      asc GET "$api/v1/apps/$app/betaGroups?limit=200" || die "list TestFlight groups: $(api_error)"
      all=$API_BODY
      IFS=, read -ra groups <<<"$TESTFLIGHT_GROUPS"
      for g in "${groups[@]}"; do
        g=$(sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//' <<<"$g")
        [[ -n $g ]] || continue
        gid=$(jq -r --arg n "$g" '.data[]? | select(.attributes.name == $n) | .id' <<<"$all" | head -1)
        [[ -n $gid ]] || die "no TestFlight group '$g' (names are case-sensitive)"
        asc POST "$api/v1/betaGroups/$gid/relationships/builds" "$(jq -cn --arg b "$build" '{data: [{type: "builds", id: $b}]}')" \
          || die "add the build to group $g: $(api_error)"
        echo "added to TestFlight group $g"
        if jq -e --arg id "$gid" 'any(.data[]?; .id == $id and .attributes.isInternalGroup == false)' <<<"$all" >/dev/null; then
          echo "::warning::TestFlight group $g has external testers: they get build $BUILD_NUMBER only after Beta App Review. Submit it in App Store Connect (TestFlight > $g) unless this version has passed it before."
        fi
      done
    fi
  fi
  { echo "### App Store Connect"; echo; echo "\`$BUNDLE_ID\` $VERSION ($BUILD_NUMBER) $did"; } >>"${GITHUB_STEP_SUMMARY:-/dev/null}"
  exit 0
fi

# --- submit
case ${RELEASE_TYPE:=AFTER_APPROVAL} in AFTER_APPROVAL|MANUAL) ;; *) die "release-type must be AFTER_APPROVAL or MANUAL" ;; esac
wait_valid present
echo "build-id=$build" >>"$GITHUB_OUTPUT"
asc GET "$api/v1/apps/$app/appStoreVersions?filter%5BversionString%5D=$(q "$VERSION")&filter%5Bplatform%5D=IOS" || die "find version $VERSION: $(api_error)"
version_id=$(jq -r '.data[0].id // empty' <<<"$API_BODY")
state=$(jq -r '.data[0].attributes.appVersionState // .data[0].attributes.appStoreState // empty' <<<"$API_BODY")
# This version with this build is on its way already: a run that was run again.
case $state in
  WAITING_FOR_REVIEW|IN_REVIEW|PENDING_APPLE_RELEASE|PENDING_DEVELOPER_RELEASE|PROCESSING_FOR_DISTRIBUTION|PROCESSING_FOR_APP_STORE|ACCEPTED|READY_FOR_DISTRIBUTION|READY_FOR_SALE)
    asc GET "$api/v1/appStoreVersions/$version_id/build" || die "find the build of version $VERSION: $(api_error)"
    if [[ $(jq -r '.data.id // empty' <<<"$API_BODY") == "$build" ]]; then
      echo "::notice::App Store version $VERSION with build $BUILD_NUMBER is $state already: nothing to submit"
      { echo "### App Store"; echo; echo "\`$BUNDLE_ID\` $VERSION ($BUILD_NUMBER) is $state already"; } >>"${GITHUB_STEP_SUMMARY:-/dev/null}"
      exit 0
    fi ;;
esac
if [[ -z $version_id ]]; then
  # An app has one version open for editing at a time: a new app's 1.0, or one that was rejected or withdrawn. Apple
  # refuses a second one, so that one gets this number, as when you edit it in App Store Connect.
  asc GET "$api/v1/apps/$app/appStoreVersions?filter%5BappVersionState%5D=PREPARE_FOR_SUBMISSION,DEVELOPER_REJECTED,REJECTED,METADATA_REJECTED,INVALID_BINARY&filter%5Bplatform%5D=IOS" \
    || die "find an open version: $(api_error)"
  version_id=$(jq -r '.data[0].id // empty' <<<"$API_BODY") was=$(jq -r '.data[0].attributes.versionString // empty' <<<"$API_BODY")
  if [[ -n $version_id ]]; then
    asc PATCH "$api/v1/appStoreVersions/$version_id" "$(jq -cn --arg id "$version_id" --arg v "$VERSION" '{data: {type: "appStoreVersions", id: $id, attributes: {versionString: $v}}}')" \
      || die "rename App Store version $was, which is open, to $VERSION: $(api_error)"
    echo "::notice::App Store version $was was open for editing: it is $VERSION now, with the texts and screenshots it had"
  fi
fi
if [[ -z $version_id ]]; then
  body=$(jq -cn --arg v "$VERSION" --arg r "$RELEASE_TYPE" --arg app "$app" --arg b "$build" '{data: {type: "appStoreVersions",
    attributes: {platform: "IOS", versionString: $v, releaseType: $r},
    relationships: {app: {data: {type: "apps", id: $app}}, build: {data: {type: "builds", id: $b}}}}}')
  asc POST "$api/v1/appStoreVersions" "$body" || die "create App Store version $VERSION: $(api_error)"
  version_id=$(jq -er .data.id <<<"$API_BODY") || die "no appStoreVersion id"
  echo "created App Store version $VERSION"
else
  case $state in
    READY_FOR_SALE|READY_FOR_DISTRIBUTION|PENDING_DEVELOPER_RELEASE|PROCESSING_FOR_DISTRIBUTION|PROCESSING_FOR_APP_STORE|ACCEPTED)
      die "App Store version $VERSION is already $state: release a new version number" ;;
  esac
  asc PATCH "$api/v1/appStoreVersions/$version_id/relationships/build" "$(jq -cn --arg b "$build" '{data: {type: "builds", id: $b}}')" \
    || die "attach build $BUILD_NUMBER to version $VERSION: $(api_error)"
  asc PATCH "$api/v1/appStoreVersions/$version_id" "$(jq -cn --arg id "$version_id" --arg r "$RELEASE_TYPE" '{data: {type: "appStoreVersions", id: $id, attributes: {releaseType: $r}}}')" \
    || die "set the release type: $(api_error)"
fi

asc GET "$api/v1/reviewSubmissions?filter%5Bapp%5D=$app&filter%5Bplatform%5D=IOS&filter%5Bstate%5D=READY_FOR_REVIEW,WAITING_FOR_REVIEW,IN_REVIEW,UNRESOLVED_ISSUES" \
  || die "list review submissions: $(api_error)"
open=$(jq -c '[.data[]? | {id, state: .attributes.state}]' <<<"$API_BODY")
if jq -e 'any(.[]; .state == "UNRESOLVED_ISSUES")' <<<"$open" >/dev/null; then
  die "version $VERSION has build $BUILD_NUMBER now, but Apple rejected the app's last submission and waits for an answer, which only a person can give: in App Store Connect open App Review, answer or remove the rejected items, and press 'Resubmit to App Review'. That submits this version, so don't run this job again."
fi
if [[ $(jq -r '[.[] | select(.state != "READY_FOR_REVIEW")] | length' <<<"$open") != 0 ]]; then
  die "a review submission is already $(jq -r '[.[] | select(.state != "READY_FOR_REVIEW") | .state][0]' <<<"$open") for this app: wait for it, or cancel it in App Store Connect"
fi
submission=$(jq -r '.[0].id // empty' <<<"$open")
was_open=$submission
if [[ -z $submission ]]; then
  asc POST "$api/v1/reviewSubmissions" "$(jq -cn --arg app "$app" '{data: {type: "reviewSubmissions", attributes: {platform: "IOS"},
    relationships: {app: {data: {type: "apps", id: $app}}}}}')" || die "create a review submission: $(api_error)"
  submission=$(jq -er .data.id <<<"$API_BODY") || die "no reviewSubmission id"
fi
# A submission that was open already may hold this version (a run that stopped here), or only other things, such as an
# in-app event: those must not go to review without it. So look, and take no refusal for "already added".
added=''
if [[ -n $was_open ]]; then
  asc GET "$api/v1/reviewSubmissions/$submission/items?include=appStoreVersion&limit=200" || die "list the submission's items: $(api_error)"
  added=$(jq -r --arg v "$version_id" '[.data[]? | select(.attributes.state != "REMOVED" and .relationships.appStoreVersion.data.id == $v)] | .[0].id // empty' <<<"$API_BODY")
fi
if [[ -n $added ]]; then
  echo "version $VERSION is already in the submission"
elif ! asc POST "$api/v1/reviewSubmissionItems" "$(jq -cn --arg s "$submission" --arg v "$version_id" '{data: {type: "reviewSubmissionItems",
  relationships: {reviewSubmission: {data: {type: "reviewSubmissions", id: $s}}, appStoreVersion: {data: {type: "appStoreVersions", id: $v}}}}}')"; then
  die "add version $VERSION to the submission: $(api_error) - is the version's metadata (What's New, screenshots) complete?"
fi
asc PATCH "$api/v1/reviewSubmissions/$submission" "$(jq -cn --arg s "$submission" '{data: {type: "reviewSubmissions", id: $s, attributes: {submitted: true}}}')" \
  || die "submit for review: $(api_error)"
echo "submitted $BUNDLE_ID $VERSION ($BUILD_NUMBER) for App Review ($RELEASE_TYPE)"
{ echo "### App Store"; echo; echo "\`$BUNDLE_ID\` $VERSION ($BUILD_NUMBER) submitted for review, release $RELEASE_TYPE"; } >>"${GITHUB_STEP_SUMMARY:-/dev/null}"
