#!/usr/bin/env bash
# Log in to HashiCorp Vault or OpenBao (same HTTP API) and export secrets as masked env vars.
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/common.sh"

URL=${VAULT_URL:?url is required}
URL=${URL%/}
METHOD=${METHOD:-jwt}
MOUNT=${MOUNT:-$METHOD}
curl_opts=(-sS --retry 3 --connect-timeout 10)
[[ -n ${NAMESPACE:-} ]] && curl_opts+=(-H "X-Vault-Namespace: $NAMESPACE")
ca_file=''
if [[ -n ${CA_CERT:-} ]]; then
  ca_file="$(state_dir)/vault-ca-$RANDOM.pem"
  printf '%s\n' "$CA_CERT" >"$ca_file"
  curl_opts+=(--cacert "$ca_file")
fi

# cert: the client certificate and key go to curl in 0600 files, for every request (a server can require one on all).
cert_file='' key_file=''
if [[ $METHOD == cert ]]; then
  [[ $URL == https://* ]] || die "method cert needs an https url: the client certificate is part of the TLS handshake"
  [[ ${CLIENT_CERT:-} == *'-----BEGIN CERTIFICATE-----'* ]] || die "client-cert is required for method cert (PEM)"
  [[ ${CLIENT_KEY:-} =~ -----BEGIN\ ([A-Z]+\ )?PRIVATE\ KEY----- ]] || die "client-key is required for method cert (PEM, no passphrase)"
  [[ $CLIENT_KEY != *ENCRYPTED* ]] || die "client-key has a passphrase: give it without one (it is a secret already)"
  cert_file=$(mktemp "$(state_dir)/vault-cert.XXXXXX") key_file=$(mktemp "$(state_dir)/vault-key.XXXXXX")
  chmod 600 "$cert_file" "$key_file"
  printf '%s\n' "$CLIENT_CERT" >"$cert_file"
  printf '%s\n' "$CLIENT_KEY" >"$key_file"
  curl_opts+=(--cert "$cert_file" --key "$key_file")
fi

# api VERB PATH [JSON_BODY] -> response body; dies with Vault's error message on non-2xx.
api() {
  local args=("${curl_opts[@]}" -X "$1" -w '\n%{http_code}') out code
  [[ -n ${token:-} ]] && args+=(-H "X-Vault-Token: $token")
  [[ -n ${3:-} ]] && args+=(-H 'Content-Type: application/json' --data "$3")
  out=$(curl "${args[@]}" "$URL/v1/$2") || die "cannot reach $URL"
  code=${out##*$'\n'}
  out=${out%$'\n'*}
  [[ $code == 2* ]] || die "$1 /v1/$2 -> HTTP $code: $(jq -c '.errors // .' <<<"$out" 2>/dev/null || echo "$out")"
  printf '%s' "$out"
}

token=''
login_path="auth/$MOUNT/login"
case $METHOD in
  jwt)
    oidc_token "${AUDIENCE:-}"
    body=$(jq -n --arg role "${ROLE:?role is required for jwt}" --arg jwt "$OIDC_TOKEN" '{role: $role, jwt: $jwt}') ;;
  kubernetes)
    body=$(jq -n --arg role "${ROLE:?role is required for kubernetes}" \
      --rawfile jwt "${K8S_TOKEN_PATH:-/var/run/secrets/kubernetes.io/serviceaccount/token}" '{role: $role, jwt: $jwt}') ;;
  approle)
    body=$(jq -n --arg r "${ROLE_ID:?role-id is required for approle}" --arg s "${SECRET_ID:-}" '{role_id: $r, secret_id: $s}') ;;
  ldap|userpass)
    login_path+="/${USERNAME:?username is required for $METHOD}"
    body=$(jq -n --arg p "${PASSWORD:?password is required for $METHOD}" '{password: $p}') ;;
  cert)
    # With no role name, the server tries every role of the mount that trusts the certificate.
    body=$(jq -n --arg n "${ROLE:-}" 'if $n == "" then {} else {name: $n} end') ;;
  token)
    token=${TOKEN:?token is required for method token} ;;
  *)
    die "unsupported method '$METHOD' (jwt|kubernetes|approle|ldap|userpass|cert|token)" ;;
esac

if [[ -z $token ]]; then
  resp=$(api POST "$login_path" "$body")
  token=$(jq -r '.auth.client_token // empty' <<<"$resp")
  [[ -n $token ]] || die "login returned no token"
  mask "$token"
  # Tokens we created get revoked by auth/cleanup; a caller-supplied token is left alone. The client certificate comes
  # after the token, and only for cert: an older auth/cleanup in the same job then still revokes the others.
  if [[ -n $cert_file ]]; then
    printf '%s\x1f%s\x1f%s\x1f%s\x1f%s\x1f%s\n' "$URL" "${NAMESPACE:-}" "$ca_file" "$token" "$cert_file" "$key_file" >>"$(state_dir)/vault-tokens"
  else
    printf '%s\x1f%s\x1f%s\x1f%s\n' "$URL" "${NAMESPACE:-}" "$ca_file" "$token" >>"$(state_dir)/vault-tokens"
  fi
  echo "Logged in to $URL via $METHOD (ttl $(jq -r '.auth.lease_duration' <<<"$resp")s)"
fi

# Secrets: one per line, "path key | ENV_NAME". KV v2 paths include /data/ (secret/data/app).
# Read each path once: dynamic engines (database, ldap, aws) return new creds on every read. Kept in memory, in two
# lists (bash 3.2 has no associative arrays).
read_paths=() read_bodies=()
read_once() {
  local i
  for ((i = 0; i < ${#read_paths[@]}; i++)); do
    if [[ ${read_paths[i]} == "$1" ]]; then body=${read_bodies[i]}; return 0; fi
  done
  body=$(api GET "$1")
  read_paths+=("$1") read_bodies+=("$body")
}
while IFS= read -r line; do
  [[ $line =~ ^[[:space:]]*(#.*)?$ ]] && continue
  [[ $line =~ ^[[:space:]]*([^[:space:]]+)[[:space:]]+([^[:space:]|]+)[[:space:]]*\|[[:space:]]*([^[:space:]]+)[[:space:]]*$ ]] \
    || die "bad secrets line '$line' (want: path key | ENV_NAME)"
  path=${BASH_REMATCH[1]} key=${BASH_REMATCH[2]} name=${BASH_REMATCH[3]}
  read_once "$path"
  value=$(jq -r --arg k "$key" '
    (if (.data.data|type) == "object" and (.data.metadata|type) == "object" then .data.data else .data end) as $d
    | if ($d|type) == "object" and ($d|has($k)) then ($d[$k] | if type == "string" then . else tojson end)
      else error("missing") end' <<<"$body" 2>/dev/null) || die "key '$key' not found at '$path'"
  export_secret "$name" "$value"
  echo "Exported $path $key -> $name"
done <<<"${SECRETS:-}"

if [[ ${EXPORT_TOKEN:-false} == true ]]; then
  export_secret VAULT_TOKEN "$token"
  export_secret BAO_TOKEN "$token"
  printf 'VAULT_ADDR=%s\nBAO_ADDR=%s\n' "$URL" "$URL" >>"$GITHUB_ENV"
  [[ -n ${NAMESPACE:-} ]] && printf 'VAULT_NAMESPACE=%s\nBAO_NAMESPACE=%s\n' "$NAMESPACE" "$NAMESPACE" >>"$GITHUB_ENV"
fi
exit 0
