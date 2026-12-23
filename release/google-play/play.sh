#!/usr/bin/env bash
# Google Play Developer API v3: edit -> [upload] -> track update -> commit (or validate on a dry run).
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/common.sh"
# shellcheck source=lib/store.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/store.sh"
pkg=${PACKAGE_NAME:?package-name is required} api=${API_URL:-https://androidpublisher.googleapis.com}
api=${api%/}
[[ $pkg =~ ^[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z][A-Za-z0-9_]*)+$ ]] || die "package-name is not an applicationId: '$pkg'"
[[ ${TRACK:=internal} =~ ^[A-Za-z0-9:_-]+$ ]] || die "track: bad name '$TRACK'"
case ${STATUS:=completed} in completed|draft|halted|inProgress) ;; *) die "status must be completed, inProgress, draft or halted" ;; esac
if [[ -n ${USER_FRACTION:-} ]]; then
  [[ $STATUS == inProgress || $STATUS == halted ]] || die "user-fraction needs status inProgress or halted"
  awk -v f="$USER_FRACTION" 'BEGIN { exit !(f + 0 > 0 && f + 0 < 1 && f ~ /^0?\.[0-9]+$/) }' || die "user-fraction must be between 0 and 1, e.g. 0.1"
elif [[ $STATUS == inProgress ]]; then die "status inProgress needs user-fraction"; fi
[[ -n ${FILE:-} || -n ${VERSION_CODE:-} ]] || die "give file (to upload) or version-code (to release one Play has)"
[[ -z ${FILE:-} || -f $FILE ]] || die "no such file: $FILE"
[[ -z ${VERSION_CODE:-} || $VERSION_CODE =~ ^[0-9]+$ ]] || die "version-code must be a number"
RELEASE_NOTES=${RELEASE_NOTES:-}
(( ${#RELEASE_NOTES} <= 500 )) || die "release-notes: Play allows 500 characters, got ${#RELEASE_NOTES}"

# --- token: a given access token, or the service account's JWT exchanged at its token_uri
if [[ -n ${ACCESS_TOKEN:-} ]]; then token=$ACCESS_TOKEN
else
  [[ -n ${SERVICE_ACCOUNT_JSON:-} ]] || die "give service-account-json or access-token"
  email=$(jq -er .client_email <<<"$SERVICE_ACCOUNT_JSON" 2>/dev/null) || die "service-account-json has no client_email (is it a service account key?)"
  token_uri=$(jq -r '.token_uri // "https://oauth2.googleapis.com/token"' <<<"$SERVICE_ACCOUNT_JSON")
  key=$(key_file "$(jq -r .private_key <<<"$SERVICE_ACCOUNT_JSON")")
  now=$(date +%s)
  assertion=$(jwt RS256 "$key" '{"alg":"RS256","typ":"JWT"}' "$(jq -cn --arg iss "$email" --arg aud "$token_uri" --argjson now "$now" \
    '{iss: $iss, scope: "https://www.googleapis.com/auth/androidpublisher", aud: $aud, iat: $now, exp: ($now + 600)}')") || die "could not sign the service account JWT"
  rm -f "$key"
  api POST "$token_uri" "grant_type=urn%3Aietf%3Aparams%3Aoauth%3Agrant-type%3Ajwt-bearer&assertion=$assertion" application/x-www-form-urlencoded \
    || die "service account token: $(jq -r '.error_description // .error // empty' <<<"$API_BODY" 2>/dev/null) (HTTP $HTTP_STATUS)"
  token=$(jq -er .access_token <<<"$API_BODY") || die "no access_token in the token response"
fi
mask "$token"
API_HEADERS=("Authorization: Bearer $token")

base=$api/androidpublisher/v3/applications/$pkg
api POST "$base/edits" '{}' || die "open an edit for $pkg: $(api_error) - is the service account invited to this app in Play Console?"
edit=$(jq -er .id <<<"$API_BODY") || die "no edit id"
echo "edit $edit"

code=${VERSION_CODE:-}
if [[ -n ${FILE:-} ]]; then
  case $FILE in *.aab) kind=bundles ;; *.apk) kind=apks ;; *) die "file must be an .aab or .apk" ;; esac
  echo "uploading $(basename "$FILE") ($(file_size "$FILE") bytes)"
  if api POST "$api/upload/androidpublisher/v3/applications/$pkg/edits/$edit/$kind?uploadType=media" "@$FILE" application/octet-stream; then
    code=$(jq -er .versionCode <<<"$API_BODY") || die "upload: no versionCode in the response"
  elif [[ $HTTP_STATUS == 403 || $HTTP_STATUS == 400 ]] && grep -qi 'already been used' <<<"$(api_error)"; then
    # A re-run after a committed upload: carry on only if Play has this very file.
    err=$(api_error) sha=$(file_sha256 "$FILE")
    api GET "$base/edits/$edit/$kind" || die "list $kind: $(api_error)"
    code=$(jq -r --arg s "$sha" --arg k "$kind" '.[$k][]? | select(.sha256 == $s) | .versionCode' <<<"$API_BODY" | head -1)
    [[ -n $code ]] || die "upload: $err - a different file with this versionCode is in Play; build with a higher build number"
    echo "Play already has this file as versionCode $code"
  else die "upload: $(api_error)"; fi
  if [[ -n ${MAPPING_FILE:-} ]]; then
    [[ -f $MAPPING_FILE ]] || die "no such mapping-file: $MAPPING_FILE"
    api POST "$api/upload/androidpublisher/v3/applications/$pkg/edits/$edit/apks/$code/deobfuscationFiles/proguard?uploadType=media" "@$MAPPING_FILE" application/octet-stream \
      || die "mapping upload: $(api_error)"
  fi
fi

release=$(jq -cn --arg code "$code" --arg status "$STATUS" --arg name "${RELEASE_NAME:-}" --arg notes "${RELEASE_NOTES:-}" \
  --arg lang "${RELEASE_NOTES_LANGUAGE:-en-US}" --arg frac "${USER_FRACTION:-}" '
  {versionCodes: [$code], status: $status}
  + (if $name != "" then {name: $name} else {} end)
  + (if $notes != "" then {releaseNotes: [{language: $lang, text: $notes}]} else {} end)
  + (if $frac != "" then {userFraction: ($frac | tonumber)} else {} end)')
api PUT "$base/edits/$edit/tracks/$TRACK" "$(jq -cn --arg t "$TRACK" --argjson r "$release" '{track: $t, releases: [$r]}')" \
  || die "track $TRACK: $(api_error)"

if [[ ${DRY_RUN:-false} == true ]]; then
  api POST "$base/edits/$edit:validate" || die "validate: $(api_error)"
  api DELETE "$base/edits/$edit" || true
  echo "dry run: the edit validated (versionCode $code on $TRACK, $STATUS); not committed"
else
  q=''; [[ ${NOT_FOR_REVIEW:-false} == true ]] && q='?changesNotSentForReview=true'
  api POST "$base/edits/$edit:commit$q" || die "commit: $(api_error)"
  echo "released versionCode $code of $pkg on $TRACK ($STATUS${USER_FRACTION:+, $USER_FRACTION of users})"
fi
echo "version-code=$code" >>"$GITHUB_OUTPUT"
{ echo "### Google Play"; echo; echo "\`$pkg\` versionCode **$code** on **$TRACK** ($STATUS)$([[ ${DRY_RUN:-} == true ]] && echo ', dry run')"; } >>"${GITHUB_STEP_SUMMARY:-/dev/null}"
