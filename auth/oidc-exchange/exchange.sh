#!/usr/bin/env bash
# OAuth token request: RFC 8693 token exchange or client credentials; exports the access token, masked.
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/common.sh"
: "${CLIENT_SECRET:=}" "${SUBJECT_TOKEN:=}" "${SUBJECT_TOKEN_TYPE:=urn:ietf:params:oauth:token-type:jwt}" "${GITHUB_AUDIENCE:=}"
: "${AUDIENCE:=}" "${RESOURCE:=}" "${SCOPE:=}" "${CLIENT_AUTH:=none}" "${ENV_NAME:=IDP_ACCESS_TOKEN}"
# Whole-authority match, no userinfo: "http://localhost:@evil.example/" must not pass as localhost.
[[ $TOKEN_URL =~ ^https://[^/@?#[:space:]]+(/[^[:space:]]*)?$ \
  || $TOKEN_URL =~ ^http://(127\.0\.0\.1|localhost)(:[0-9]+)?(/[^[:space:]]*)?$ ]] \
  || die "token-url must be https:// (http only for localhost), without user info"
mask "$CLIENT_SECRET"
mask "$SUBJECT_TOKEN"

uri() { printf '%s' "$1" | jq -sRr @uri; }
# Form fields go to curl through a 0600 file, so no secret appears in the process list.
form="$(state_dir)/oauth-form"
(umask 077; : >"$form")
field() {
  local sep=''
  [[ ! -s $form ]] || sep='&'
  if [[ -n $2 ]]; then printf '%s%s=%s' "$sep" "$1" "$(uri "$2")" >>"$form"; fi
}

case $GRANT_TYPE in
  token-exchange)
    if [[ -z $SUBJECT_TOKEN ]]; then oidc_token "$GITHUB_AUDIENCE"; SUBJECT_TOKEN=$OIDC_TOKEN; fi
    field grant_type urn:ietf:params:oauth:grant-type:token-exchange
    field subject_token "$SUBJECT_TOKEN"
    field subject_token_type "$SUBJECT_TOKEN_TYPE"
    field requested_token_type urn:ietf:params:oauth:token-type:access_token
    ;;
  client-credentials) field grant_type client_credentials ;;
  *) die "grant-type must be token-exchange or client-credentials" ;;
esac
field audience "$AUDIENCE"
field resource "$RESOURCE"
field scope "$SCOPE"
while IFS= read -r line; do
  [[ -n ${line//[[:space:]]/} ]] || continue
  [[ $line =~ ^([A-Za-z0-9_.-]+)=(.+)$ ]] || die "extra-fields: each line must be name=value"
  name=${BASH_REMATCH[1]} value=${BASH_REMATCH[2]}
  ! grep -qE "(^|[&])$name=" "$form" || die "extra-fields: $name has an input of its own"
  field "$name" "$value"
done <<<"${EXTRA_FIELDS:-}"

auth=()
case $CLIENT_AUTH in
  secret-basic)
    [[ -n $CLIENT_SECRET ]] || die "client-auth secret-basic needs client-secret"
    # RFC 6749 2.3.1: form-encode id and secret before base64. Passed as a header file, not argv.
    printf 'Authorization: Basic %s\n' "$(printf '%s:%s' "$(uri "$CLIENT_ID")" "$(uri "$CLIENT_SECRET")" | base64 | tr -d '\n')" >"$form.hdr"
    auth=(-H "@$form.hdr")
    ;;
  secret-post)
    [[ -n $CLIENT_SECRET ]] || die "client-auth secret-post needs client-secret"
    field client_id "$CLIENT_ID"; field client_secret "$CLIENT_SECRET" ;;
  github-assertion)
    oidc_token "$GITHUB_AUDIENCE"
    field client_id "$CLIENT_ID"
    field client_assertion_type urn:ietf:params:oauth:client-assertion-type:jwt-bearer
    field client_assertion "$OIDC_TOKEN" ;;
  none) field client_id "$CLIENT_ID" ;;
  *) die "client-auth must be secret-basic, secret-post, github-assertion or none" ;;
esac

resp=$(curl -sS --proto '=https,http' --max-redirs 0 --retry 3 -w '\n%{http_code}' ${auth[@]+"${auth[@]}"} -H 'Accept: application/json' \
  --data "@$form" "$TOKEN_URL") || { rm -f "$form" "$form.hdr"; die "token request to $TOKEN_URL failed"; }
rm -f "$form" "$form.hdr"
code=${resp##*$'\n'} body=${resp%$'\n'*}
token=$(jq -r '.access_token // empty' <<<"$body" 2>/dev/null || true)
if [[ $code != 200 || -z $token ]]; then
  # Error bodies carry error / error_description only; never print a body that holds a token.
  die "token request failed (HTTP $code): $(jq -r '[.error, .error_description] | map(select(.)) | join(": ")' <<<"$body" 2>/dev/null || echo 'non-JSON response')"
fi
export_secret "$ENV_NAME" "$token"
{
  echo "expires-in=$(jq -r '.expires_in // empty' <<<"$body")"
  echo "issued-token-type=$(jq -r '.issued_token_type // empty' <<<"$body")"
} >>"$GITHUB_OUTPUT"
echo "Got an access token from $TOKEN_URL into \$$ENV_NAME"
