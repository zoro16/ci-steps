# shellcheck shell=bash
# shellcheck disable=SC2034 # API_BODY / HTTP_STATUS are read by the callers
# Helpers for the app store actions (release/google-play, release/app-store, release/appgallery). Source after
# common.sh. Needs curl, jq, openssl. bash 3.2 compatible (the App Store action may run on macOS).

b64url() { openssl base64 -A | tr '+/' '-_' | tr -d '='; }

# jwt ALG KEYFILE HEADER_JSON PAYLOAD_JSON: a signed JWT. ALG RS256 (Google service accounts) or ES256 (App Store
# Connect). openssl signs ECDSA as DER; JWS wants the raw 32-byte R and S concatenated.
jwt() {
  local alg=$1 key=$2 input sig ints r s
  input="$(printf '%s' "$3" | b64url).$(printf '%s' "$4" | b64url)"
  case $alg in
    RS256) sig=$(printf '%s' "$input" | openssl dgst -sha256 -sign "$key" | b64url) || return 1 ;;
    ES256)
      ints=$(printf '%s' "$input" | openssl dgst -sha256 -sign "$key" | openssl asn1parse -inform DER 2>/dev/null \
        | sed -nE 's/.*INTEGER[[:space:]]*:([0-9A-Fa-f]+).*/\1/p') || return 1
      r=$(sed -n 1p <<<"$ints") s=$(sed -n 2p <<<"$ints")
      [[ -n $r && -n $s ]] || return 1
      sig=$( { hex32 "$r"; hex32 "$s"; } | hex_bytes | b64url) ;;
    *) die "jwt: unknown algorithm $alg" ;;
  esac
  printf '%s.%s\n' "$input" "$sig"
}
# hex32 HEX: HEX as exactly 64 hex digits (asn1parse drops leading zeros; DER may add a 00 sign byte).
hex32() {
  local h=$1
  while (( ${#h} < 64 )); do h=0$h; done
  printf '%s' "${h: -64}"
}
# hex_bytes: stdin hex digits to bytes, without xxd.
# shellcheck disable=SC2001 # bash 3.2 has no & in ${x//} replacements
hex_bytes() { local h; h=$(cat); printf '%b' "$(sed 's/../\\x&/g' <<<"$h")"; }

# key_file PEM: write a private key to the job's private state dir; prints the path.
key_file() {
  local f; f=$(mktemp "$(state_dir)/key.XXXXXX")
  printf '%s\n' "$1" >"$f"
  openssl pkey -in "$f" -noout 2>/dev/null || { rm -f "$f"; die "the private key is not a PEM key"; }
  echo "$f"
}

# api METHOD URL [BODY [CONTENT_TYPE]]: a request with the headers in API_HEADERS (array). Sets API_BODY (the response)
# and HTTP_STATUS, in this shell (call it directly, not in $(...)). Returns 1 on curl errors and statuses >= 300.
# BODY @FILE sends a file. Retries connection failures and 429 / 5xx (curl --retry). Headers and body can hold secrets:
# they go to curl on stdin and in a 0600 file, not as arguments.
API_HEADERS=() API_BODY='' HTTP_STATUS=''
api() {
  local method=$1 url=$2 body=${3-} type=${4:-application/json} out sent=''
  out=$(mktemp)
  local args=(-sS -o "$out" -w '%{http_code}' -X "$method" --retry 3 --retry-connrefused)
  if [[ -n $body && $body != @* ]]; then sent=$(mktemp) && printf '%s' "$body" >"$sent" && body=@$sent; fi
  if [[ -n $body ]]; then args+=(-H "Content-Type: $type" --data-binary "$body"); fi
  API_BODY=''
  if [[ ${#API_HEADERS[@]} -gt 0 ]]; then
    HTTP_STATUS=$(curl "${args[@]}" -H @- "$url" <<<"$(printf '%s\n' "${API_HEADERS[@]}")") || HTTP_STATUS=000
  else HTTP_STATUS=$(curl "${args[@]}" "$url") || HTTP_STATUS=000; fi
  API_BODY=$(cat "$out"); rm -f "$out" ${sent:+"$sent"}
  [[ $HTTP_STATUS =~ ^2[0-9][0-9]$ ]]
}
# api_error [BODY]: the error message of a Google, Apple or Huawei error response (default API_BODY), with the status.
api_error() {
  local m
  m=$(jq -r '(.error.message // (.errors // [] | map(.detail // .title) | join("; ") | select(. != ""))
    // .ret.msg // .message // empty)' <<<"${1-$API_BODY}" 2>/dev/null | head -c 500)
  echo "HTTP $HTTP_STATUS${m:+: $m}"
}

# file_size FILE / file_sha256 FILE (portable)
file_size() { wc -c <"$1" | tr -d ' '; }
file_sha256() { sha256_of "$1"; }
