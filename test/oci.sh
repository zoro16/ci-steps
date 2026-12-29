#!/usr/bin/env bash
# auth/oci and its cleanup against a stub identity domain and a stub GitHub OIDC endpoint (test/fixtures/oci/idcs.py,
# HTTPS with a throwaway CA): the token exchange request, the config the OCI CLI, SDKs and Terraform read, the
# fingerprint (computed here a second way), secrets kept off curl's command line, the refusals, and the cleanup.
# shellcheck disable=SC2015 # "check && ok || bad": ok and bad always succeed, so only one of them runs
set -euo pipefail
cd "$(dirname "$0")/.."
root=$PWD
for c in python3 openssl curl jq; do command -v "$c" >/dev/null || { echo "test/oci.sh needs $c"; exit 1; }; done
t=$(mktemp -d)
stub=''
finish() { [[ -z $stub ]] || { kill "$stub" && wait "$stub"; } 2>/dev/null || true; rm -rf "$t"; }
trap finish EXIT
n=0 checks=0
ok() { checks=$((checks + 1)); echo "✓ $1"; }
bad() { checks=$((checks + 1)); n=$((n + 1)); echo "✗ $1"; }

test/fixtures/vault/tls.sh "$t/tls" 0 >/dev/null
port=$((20000 + RANDOM % 20000))
python3 -I test/fixtures/oci/idcs.py "$port" "$t/tls/server.pem" "$t/tls/server.key" "$t/requests" 2>"$t/stub.err" &
stub=$!
for _ in $(seq 50); do curl -fsS -o /dev/null --cacert "$t/tls/ca.pem" "https://127.0.0.1:$port/oidc?x=1" 2>/dev/null && break; sleep 0.2; done
: >"$t/requests"
domain=https://127.0.0.1:$port

# A curl that logs its arguments, to show no secret is on its command line.
mkdir -p "$t/bin"
printf '#!/bin/sh\nprintf "%%s\\n" "$*" >>"%s"\nexec "%s" "$@"\n' "$t/curl-args" "$(command -v curl)" >"$t/bin/curl"
chmod +x "$t/bin/curl"

new_job() { rm -rf "$t/job" && mkdir -p "$t/job/home" "$t/job/rt" && : >"$t/job/env" && : >"$t/job/out" && : >"$t/requests" && : >"$t/curl-args"; }
run() {
  local script=$1; shift
  env -i PATH="$t/bin:$PATH" HOME="$t/job/home" RUNNER_TEMP="$t/job/rt" GITHUB_ENV="$t/job/env" GITHUB_OUTPUT="$t/job/out" \
    CURL_CA_BUNDLE="$t/tls/ca.pem" ACTIONS_ID_TOKEN_REQUEST_URL="$domain/oidc?api-version=2.0" ACTIONS_ID_TOKEN_REQUEST_TOKEN=req-token \
    "$@" "$BASH" "$root/$script" >"$t/job/log" 2>&1
}
env_get() { awk -v n="$1" 'd != "" { if ($0 == d) { d = ""; v = buf; buf = "" } else buf = buf (buf == "" ? "" : "\n") $0; next }
  index($0, n "<<") == 1 { d = substr($0, length(n) + 3); buf = ""; next } index($0, n "=") == 1 { v = substr($0, length(n) + 2) }
  END { printf "%s", v }' "$t/job/env"; }
said() { grep -qF -- "$1" "$t/job/log"; }
conf() { sed -n "s/^$1=//p" "$cfg"; }
# The fingerprint, a second way: python's md5 of the DER public key.
fp() { openssl pkey -in "$1" -pubout -outform DER 2>/dev/null | python3 -I -c 'import hashlib, sys; h = hashlib.md5(sys.stdin.buffer.read()).hexdigest(); print(":".join(h[i:i + 2] for i in range(0, 32, 2)))'; }
# shellcheck disable=SC2012 # one file, a name the action chose: ls -l is the portable way to read its mode
mode() { ls -l "$1" | cut -c1-10; }
TEN=ocid1.tenancy.oc1..aaaaaaaaexampletenancy
OIDC=(METHOD=oidc "TENANCY=$TEN" REGION=eu-frankfurt-1 DOMAIN_URL="$domain" CLIENT_ID=ci-client CLIENT_SECRET=ci-secret AUDIENCE=ci-oci)

# --- oidc
new_job
if run auth/oci/oci.sh "${OIDC[@]}"; then ok "oidc: logged in"; else bad "oidc failed: $(cat "$t/job/log")"; fi
cfg=$(env_get OCI_CLI_CONFIG_FILE)
[[ -f $cfg && $(sed -n 1p "$cfg") == '[DEFAULT]' && $(conf tenancy) == "$TEN" && $(conf region) == eu-frankfurt-1 ]] \
  && ok "the config names the profile, tenancy and region" || bad "config: $(cat "$cfg" 2>&1)"
key=$(conf key_file) tok=$(conf security_token_file)
upst=$(cat "$tok" 2>/dev/null || true)
[[ $upst == *.*.* && $(cut -d. -f2 <<<"$upst" | tr '_-' '/+' | { read -r p; while ((${#p} % 4)); do p+='='; done; openssl base64 -d -A <<<"$p"; } | jq -r .sub) == ci-service-user ]] \
  && ok "security_token_file holds the UPST" || bad "token file: '$upst'"
[[ $(conf fingerprint) == "$(fp "$key")" && -n $(conf fingerprint) ]] && ok "the fingerprint is the key's (MD5 of the DER, a:b:..)" || bad "fingerprint $(conf fingerprint), key's $(fp "$key")"
[[ $(mode "$key") == -rw------- && $(mode "$tok") == -rw------- && $(mode "$cfg") == -rw------- ]] && ok "key, token and config are 0600" || bad "modes: $(mode "$key") $(mode "$tok") $(mode "$cfg")"
[[ $cfg == "$t/job/rt/"* ]] && ok "the config is in the state directory, outside the workspace" || bad "config at $cfg"
sent=$(jq -r 'select(.path == "/oauth2/v1/token") | .form.public_key' "$t/requests")
[[ -n $sent && $sent == "$(openssl pkey -in "$key" -pubout -outform DER | openssl base64 -A)" ]] && ok "public_key sent is the key's, base64 DER" || bad "public_key sent: ${sent:0:40}"
req=$(jq -c 'select(.path == "/oauth2/v1/token") | .form | {grant_type, requested_token_type, subject_token_type}' "$t/requests")
[[ $req == '{"grant_type":"urn:ietf:params:oauth:grant-type:token-exchange","requested_token_type":"urn:oci:token-type:oci-upst","subject_token_type":"jwt"}' ]] \
  && ok "an RFC 8693 exchange for urn:oci:token-type:oci-upst" || bad "request: $req"
[[ $(jq -r 'select(.path == "/oidc") | .audience' "$t/requests") == ci-oci && $(jq -r 'select(.path == "/oidc") | .auth' "$t/requests") == 'bearer req-token' ]] \
  && ok "the GitHub token is asked for the audience given" || bad "oidc request: $(grep oidc "$t/requests")"
if ! grep -qE 'ci-secret|Y2ktY2xpZW50OmNpLXNlY3JldA|eyJ' "$t/curl-args"; then ok "client secret and tokens never on curl's command line"
else bad "curl args: $(cat "$t/curl-args")"; fi
grep -qxF "::add-mask::$upst" "$t/job/log" && ! grep -qF "$upst" < <(grep -v '^::add-mask::' "$t/job/log") && ok "the UPST is masked and never printed" || bad "UPST not masked"
said 'for ci-service-user, until ' && ok "the log names the service user and the expiry" || bad "log: $(cat "$t/job/log")"
e="$(env_get OCI_CLI_AUTH) $(env_get OCI_AUTH) $(env_get OCI_CLI_PROFILE) $(env_get OCI_CONFIG_FILE_PROFILE) $(env_get OCI_REGION)"
[[ $e == 'security_token SecurityToken DEFAULT DEFAULT eu-frankfurt-1' ]] && ok "CLI and Terraform told: security token, profile DEFAULT" || bad "exports: $e"
[[ -L $t/job/home/.oci/config && $(readlink "$t/job/home/.oci/config") == "$cfg" ]] && ok "\$HOME/.oci/config links to it" || bad "no \$HOME/.oci/config link"
[[ $(sed -n 's/^config-file=//p' "$t/job/out") == "$cfg" ]] && ok "output config-file" || bad "output: $(cat "$t/job/out")"

run auth/cleanup/cleanup.sh || bad "cleanup failed: $(cat "$t/job/log")"
[[ ! -e $t/job/home/.oci/config && ! -L $t/job/home/.oci/config ]] && said "Removed $t/job/home/.oci/config" && ok "cleanup removes the link" || bad "link left"
[[ ! -e $key && ! -e $tok ]] && ok "cleanup removes key and token" || bad "key or token left"
[[ -z $(env_get OCI_CLI_CONFIG_FILE) && -z $(env_get OCI_AUTH) ]] && ok "cleanup blanks the OCI variables" || bad "variables left"

# --- an existing ~/.oci/config is left alone; a profile name
new_job
mkdir -p "$t/job/home/.oci" && echo '[mine]' >"$t/job/home/.oci/config"
run auth/oci/oci.sh "${OIDC[@]}" PROFILE=ci || bad "existing config: $(cat "$t/job/log")"
[[ $(cat "$t/job/home/.oci/config") == '[mine]' && ! -L $t/job/home/.oci/config ]] && said '::warning::' && ok "an existing ~/.oci/config is left alone, with a warning" || bad "existing config changed"
cfg=$(env_get OCI_CLI_CONFIG_FILE)
[[ $(sed -n 1p "$cfg") == '[ci]' && $(env_get OCI_CLI_PROFILE) == ci ]] && ok "profile ci" || bad "profile: $(sed -n 1p "$cfg")"
run auth/cleanup/cleanup.sh
[[ $(cat "$t/job/home/.oci/config") == '[mine]' ]] && ok "cleanup leaves the existing config alone" || bad "cleanup changed it"

# --- api-key
openssl genrsa -out "$t/api.pem" 2048 2>/dev/null
API=(METHOD=api-key "TENANCY=$TEN" REGION=me-jeddah-1 OCI_USER=ocid1.user.oc1..aaaaaaaaexampleuser)
new_job
if run auth/oci/oci.sh "${API[@]}" PRIVATE_KEY="$(cat "$t/api.pem")" FINGERPRINT="$(fp "$t/api.pem")"; then ok "api-key: logged in"
else bad "api-key failed: $(cat "$t/job/log")"; fi
cfg=$(env_get OCI_CLI_CONFIG_FILE)
[[ $(conf user) == ocid1.user.oc1..aaaaaaaaexampleuser && $(conf fingerprint) == "$(fp "$t/api.pem")" && -z $(conf security_token_file) ]] \
  && cmp -s <(openssl pkey -in "$(conf key_file)" -pubout) <(openssl pkey -in "$t/api.pem" -pubout) && ok "api-key config: user, fingerprint, the key, no token" || bad "api-key config: $(cat "$cfg")"
[[ "$(env_get OCI_CLI_AUTH) $(env_get OCI_AUTH)" == 'api_key ApiKey' ]] && ok "CLI and Terraform told: API key" || bad "api-key exports"
[[ ! -s $t/requests ]] && ok "api-key makes no request" || bad "api-key made requests"

# --- refusals
openssl genrsa -aes128 -passout pass:x -out "$t/locked.pem" 2048 2>/dev/null
while IFS='|' read -r name want args; do
  new_job
  eval "set -- $args"
  if run auth/oci/oci.sh "$@"; then bad "$name: accepted"
  elif said "$want"; then ok "$name: refused ($(sed -n 's/^::error:://p' "$t/job/log" | head -1 | cut -c1-110))"
  else bad "$name: failed without '$want': $(tail -2 "$t/job/log")"; fi
done <<EOF
wrong client secret|invalid_client|"\${OIDC[@]}" CLIENT_SECRET=wrong
no trust for the token|No matching identity propagation trust|"\${OIDC[@]}" AUDIENCE=untrusted
http domain|must be the identity domain's https URL|"\${OIDC[@]}" DOMAIN_URL=http://127.0.0.1:$port
no client id|client-id is required|"\${OIDC[@]}" CLIENT_ID=
no OIDC token|id-token: write|"\${OIDC[@]}" ACTIONS_ID_TOKEN_REQUEST_URL=
bad tenancy|tenancy must be a tenancy OCID|"\${OIDC[@]}" TENANCY=acme
bad region|region must be a region identifier|"\${OIDC[@]}" REGION=Frankfurt
bad profile|profile 'a b'|"\${OIDC[@]}" "PROFILE=a b"
wrong fingerprint|is not this key's|"\${API[@]}" PRIVATE_KEY="\$(cat "$t/api.pem")" FINGERPRINT=00:11:22:33:44:55:66:77:88:99:aa:bb:cc:dd:ee:ff
encrypted key|has a passphrase|"\${API[@]}" PRIVATE_KEY="\$(cat "$t/locked.pem")"
no user|user must be a user OCID|"\${API[@]}" OCI_USER= PRIVATE_KEY="\$(cat "$t/api.pem")"
unknown method|unsupported method|METHOD=session TENANCY=$TEN REGION=eu-frankfurt-1
EOF

echo "$checks checks, $n failed"
[[ $n == 0 ]] && echo "all auth/oci checks passed"
[[ $n == 0 ]]
