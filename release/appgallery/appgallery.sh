#!/usr/bin/env bash
# AppGallery Connect Publishing API v2: token -> app id -> upload URL -> PUT the file -> app-file-info (the draft's
# package) -> wait for compile status -> [app-submit, retried while AppGallery is still checking the package].
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/common.sh"
# shellcheck source=lib/store.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/store.sh"
api=${API_URL:-https://connect-api.cloud.huawei.com}; api=${api%/}
[[ -n ${CLIENT_ID:-} && -n ${CLIENT_SECRET:-} ]] || die "client-id and client-secret are required"
[[ -f ${FILE:-} ]] || die "no such file: '${FILE:-}'"
case $FILE in *.aab|*.apk) ;; *) die "file must be an .aab or .apk" ;; esac
[[ ${TIMEOUT:=1200} =~ ^[0-9]+$ ]] || die "timeout must be seconds"
REMARK=${REMARK:-}
(( ${#REMARK} <= 300 )) || die "remark: at most 300 characters"
case ${CHINESE_MAINLAND:-} in true) mainland='&chineseMainlandFlag=1' ;; false) mainland='&chineseMainlandFlag=0' ;; '') mainland='' ;;
  *) die "chinese-mainland must be true, false or empty" ;; esac
deadline=$(( $(date +%s) + TIMEOUT ))
POLL=${CI_STEPS_POLL_SECONDS:-15}
urlenc() { jq -rn --arg v "$1" '$v | @uri'; }
# ok: the call succeeded and AppGallery's ret.code is 0.
ok() { [[ $(jq -r '.ret.code // empty' <<<"$API_BODY" 2>/dev/null) == 0 ]]; }

api POST "$api/api/oauth2/v1/token" "$(CLIENT_SECRET=$CLIENT_SECRET jq -cn --arg id "$CLIENT_ID" '{grant_type: "client_credentials", client_id: $id, client_secret: env.CLIENT_SECRET}')" \
  || die "token: $(api_error)"
token=$(jq -er .access_token <<<"$API_BODY") || die "token: $(api_error)"
mask "$token"
API_HEADERS=("client_id: $CLIENT_ID" "Authorization: Bearer $token")

app=${APP_ID:-}
if [[ -z $app ]]; then
  [[ -n ${PACKAGE_NAME:-} ]] || die "give app-id or package-name"
  { api GET "$api/api/publish/v2/appid-list?packageName=$(urlenc "$PACKAGE_NAME")" && ok; } || die "app id of $PACKAGE_NAME: $(api_error)"
  app=$(jq -r --arg p "$PACKAGE_NAME" '.appids[]? | select(.key == $p) | .value' <<<"$API_BODY" | head -1)
  [[ -n $app ]] || die "no AppGallery app with package name $PACKAGE_NAME (or the API client can't see it)"
fi
[[ $app =~ ^[0-9]+$ ]] || die "app-id must be a number, got '$app'"
echo "app-id=$app" >>"$GITHUB_OUTPUT"

name=$(basename "$FILE") size=$(file_size "$FILE") sha=$(file_sha256 "$FILE")
{ api GET "$api/api/publish/v2/upload-url/for-obs?appId=$app&fileName=$(urlenc "$name")&contentLength=$size&sha256=$sha$mainland" && ok; } \
  || die "upload URL: $(api_error)"
url=$(jq -er .urlInfo.url <<<"$API_BODY") object=$(jq -er .urlInfo.objectId <<<"$API_BODY") || die "upload URL: no url / objectId"
method=$(jq -r '.urlInfo.method // "PUT"' <<<"$API_BODY")
put_headers=$(jq -r '.urlInfo.headers // {} | to_entries[] | "\(.key): \(.value)"' <<<"$API_BODY")
echo "uploading $name ($size bytes)"
status=$(curl -sS -o /dev/null -w '%{http_code}' -X "$method" ${put_headers:+-H @-} --data-binary "@$FILE" "$url" <<<"$put_headers") \
  || die "upload of $name failed"
[[ $status =~ ^2 ]] || die "upload of $name: HTTP $status"

file_type=5  # app package (APK / AAB / RPK)
body=$(jq -cn --arg n "$name" --arg o "$object" --argjson t $file_type '{fileType: $t, files: [{fileName: $n, fileDestUrl: $o}]}')
{ api PUT "$api/api/publish/v2/app-file-info?appId=$app" "$body" && ok; } || die "set the draft's package: $(api_error)"
pkg_id=$(jq -r '.pkgVersion[0] // empty' <<<"$API_BODY")
echo "package-id=$pkg_id" >>"$GITHUB_OUTPUT"
echo "the draft of app $app now has $name${pkg_id:+ (package $pkg_id)}"

if [[ -n $pkg_id ]]; then
  while :; do
    { api GET "$api/api/publish/v2/package/compile/status?appId=$app&pkgIds=$pkg_id" && ok; } || die "compile status: $(api_error)"
    state=$(jq -r --arg p "$pkg_id" '.pkgStateList[]? | select(.pkgId == $p) | .successStatus' <<<"$API_BODY")
    case $state in
      0) echo "AppGallery processed package $pkg_id"; break ;;
      2) die "AppGallery could not process package $pkg_id: $(jq -c '.pkgStateList' <<<"$API_BODY")" ;;
    esac
    (( $(date +%s) < deadline )) || die "AppGallery still processing package $pkg_id after ${TIMEOUT}s"
    sleep "$POLL"
  done
else
  echo "::warning::AppGallery's answer names no package, so whether it could process $name isn't known: look at the draft in AppGallery Connect"
fi

if [[ ${SUBMIT:-false} == true ]]; then
  q="appId=$app"; [[ -n ${REMARK:-} ]] && q+="&remark=$(urlenc "$REMARK")"
  while :; do
    api POST "$api/api/publish/v2/app-submit?$q" '{}' && ok && break
    code=$(jq -r '.ret.code // empty' <<<"$API_BODY" 2>/dev/null)
    # 204144727: still compiling; 204144735: security check in progress. Both clear in minutes.
    if [[ $code == 204144727 || $code == 204144735 ]] && (( $(date +%s) < deadline )); then
      echo "AppGallery is still checking the package ($code), retrying"; sleep "$((POLL * 4))"; continue
    fi
    die "submit: $(api_error)"
  done
  echo "submitted app $app for review"
fi
{ echo "### AppGallery"; echo; echo "app $app: \`$name\` uploaded to the draft$([[ ${SUBMIT:-} == true ]] && echo ', submitted for review')"; } >>"${GITHUB_STEP_SUMMARY:-/dev/null}"
