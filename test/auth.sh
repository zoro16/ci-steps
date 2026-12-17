#!/usr/bin/env bash
# Tests auth/vault, auth/command and auth/cleanup scripts against a dev Vault or OpenBao server.
#   VAULT_ADDR=http://127.0.0.1:8200 ROOT_TOKEN=root test/auth.sh
# jwt is tested when a GitHub OIDC token is available (CI), or locally when JWT_PUBKEY_FILE + JWT_ISSUER
# point at a fake issuer (ACTIONS_ID_TOKEN_REQUEST_URL serving {"value": "<jwt>"}).
# shellcheck disable=SC2015 # "check && ok || fail": ok always succeeds, so fail only runs when the check fails
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
: "${VAULT_ADDR:?}" "${ROOT_TOKEN:?}"

RUNNER_TEMP=$(mktemp -d); export RUNNER_TEMP
export GITHUB_ENV=$RUNNER_TEMP/env GITHUB_OUTPUT=$RUNNER_TEMP/out
trap 'rm -rf "$RUNNER_TEMP"' EXIT
pass=0
ok() { echo "ok   - $*"; pass=$((pass + 1)); }
fail() { echo "FAIL - $*" >&2; exit 1; }
# Last value written for NAME in GITHUB_ENV (both NAME=v and NAME<<DELIM forms).
env_get() {
  awk -v n="$1" '
    d != "" { if ($0 == d) { d = ""; v = buf; buf = "" } else buf = buf (buf == "" ? "" : "\n") $0; next }
    index($0, n "<<") == 1 { d = substr($0, length(n) + 3); buf = ""; next }
    index($0, n "=") == 1 { v = substr($0, length(n) + 2) }
    END { printf "%s", v }' "$GITHUB_ENV"
}
admin() { curl -fsS -H "X-Vault-Token: $ROOT_TOKEN" -X "$1" ${3:+--data "$3"} "$VAULT_ADDR/v1/$2"; }
vault_run() { env -i PATH="$PATH" RUNNER_TEMP="$RUNNER_TEMP" GITHUB_ENV="$GITHUB_ENV" VAULT_URL="$VAULT_ADDR" \
  ACTIONS_ID_TOKEN_REQUEST_URL="${ACTIONS_ID_TOKEN_REQUEST_URL:-}" ACTIONS_ID_TOKEN_REQUEST_TOKEN="${ACTIONS_ID_TOKEN_REQUEST_TOKEN:-}" \
  "$@" "$root/auth/vault/vault.sh"; }

# The service container can still be starting (no health check in the job): wait until it serves requests.
curl -fsS -o /dev/null --retry 30 --retry-all-errors --retry-delay 1 "$VAULT_ADDR/v1/sys/health"
echo "# configuring $VAULT_ADDR"
admin GET sys/mounts | jq -e '.["secret/"]' >/dev/null || admin POST sys/mounts/secret '{"type":"kv","options":{"version":"2"}}' >/dev/null
admin POST secret/data/ci/app '{"data":{"api_key":"s3cr3t-api-key","pem":"-----BEGIN-----\nline-two-secret\n-----END-----","port":5432}}' >/dev/null # gitleaks:allow (test fixture)
admin POST sys/mounts/kv1 '{"type":"kv","options":{"version":"1"}}' >/dev/null 2>&1 || true
admin POST kv1/ci '{"x":"y"}' >/dev/null
admin PUT sys/policies/acl/ci '{"policy":"path \"secret/data/ci/*\" { capabilities = [\"read\"] }"}' >/dev/null
admin POST sys/auth/approle '{"type":"approle"}' >/dev/null 2>&1 || true
admin POST auth/approle/role/ci '{"token_policies":["ci"],"token_ttl":"10m"}' >/dev/null
role_id=$(admin GET auth/approle/role/ci/role-id | jq -r .data.role_id)
secret_id=$(admin POST auth/approle/role/ci/secret-id | jq -r .data.secret_id)
admin POST sys/auth/userpass '{"type":"userpass"}' >/dev/null 2>&1 || true
admin POST auth/userpass/users/ci '{"password":"pw-ci","token_policies":["ci"]}' >/dev/null

echo "# approle + kv v2"
vault_run METHOD=approle ROLE_ID="$role_id" SECRET_ID="$secret_id" EXPORT_TOKEN=true SECRETS='
  # comment lines and blanks are ignored
  secret/data/ci/app api_key | API_KEY
  secret/data/ci/app pem     | PEM
  secret/data/ci/app port    | PORT
' >"$RUNNER_TEMP/log"
[[ $(env_get API_KEY) == s3cr3t-api-key ]] && ok "string secret exported" || fail "API_KEY"
[[ $(env_get PEM) == $'-----BEGIN-----\nline-two-secret\n-----END-----' ]] && ok "multi-line secret exported" || fail "PEM: $(env_get PEM)"
[[ $(env_get PORT) == 5432 ]] && ok "non-string value exported as JSON" || fail "PORT"
grep -qx '::add-mask::line-two-secret' "$RUNNER_TEMP/log" && ok "every line of a multi-line secret masked" || fail "mask"
grep -qx '::add-mask::s3cr3t-api-key' "$RUNNER_TEMP/log" && ok "secret masked" || fail "mask"
! grep -q s3cr3t < <(grep -v '^::add-mask::' "$RUNNER_TEMP/log") && ok "secret never printed unmasked" || fail "leak"
token=$(env_get VAULT_TOKEN)
[[ -n $token && $(env_get BAO_ADDR) == "$VAULT_ADDR" ]] && ok "export-token" || fail "export-token"

echo "# userpass (same flow as ldap: Active Directory / OpenLDAP behind the server's ldap auth method)"
vault_run METHOD=userpass USERNAME=ci PASSWORD=pw-ci SECRETS='secret/data/ci/app api_key | UP_KEY' >/dev/null
[[ $(env_get UP_KEY) == s3cr3t-api-key ]] && ok "userpass login" || fail "userpass"

echo "# token method"
vault_run METHOD=token TOKEN="$ROOT_TOKEN" SECRETS='kv1/ci x | KV1' >/dev/null
[[ $(env_get KV1) == y ]] && ok "token login + kv v1 read" || fail "kv1"

if [[ -n ${ACTIONS_ID_TOKEN_REQUEST_URL:-} ]]; then
  echo "# jwt"
  admin POST sys/auth/jwt '{"type":"jwt"}' >/dev/null 2>&1 || true
  if [[ -n ${JWT_PUBKEY_FILE:-} ]]; then
    admin POST auth/jwt/config "$(jq -n --rawfile k "$JWT_PUBKEY_FILE" --arg i "$JWT_ISSUER" '{jwt_validation_pubkeys: [$k], bound_issuer: $i}')" >/dev/null
  else
    admin POST auth/jwt/config '{"oidc_discovery_url":"https://token.actions.githubusercontent.com","bound_issuer":"https://token.actions.githubusercontent.com"}' >/dev/null
  fi
  admin POST auth/jwt/role/ci "$(jq -n --arg r "${GITHUB_REPOSITORY:?}" '{role_type: "jwt", user_claim: "repository",
    bound_audiences: ["ci-steps-test"], bound_claims: {repository: $r}, token_policies: ["ci"], token_ttl: "10m"}')" >/dev/null
  vault_run METHOD=jwt ROLE=ci AUDIENCE=ci-steps-test SECRETS='secret/data/ci/app api_key | JWT_KEY' >/dev/null
  [[ $(env_get JWT_KEY) == s3cr3t-api-key ]] && ok "jwt (OIDC) login" || fail "jwt"
else
  echo "# jwt skipped: no OIDC token source"
fi

echo "# failures"
! vault_run METHOD=userpass USERNAME=ci PASSWORD=wrong >/dev/null 2>&1 && ok "bad password fails" || fail "bad password passed"
! vault_run METHOD=token TOKEN="$ROOT_TOKEN" SECRETS='secret/data/ci/app nope | X' >/dev/null 2>&1 && ok "missing key fails" || fail "missing key"
! vault_run METHOD=token TOKEN="$ROOT_TOKEN" SECRETS='secret/data/ci/app api_key | PATH' >/dev/null 2>&1 && ok "reserved env name refused" || fail "PATH accepted"
! vault_run METHOD=token TOKEN="$ROOT_TOKEN" SECRETS='secret/data/ci/app api_key' >/dev/null 2>&1 && ok "malformed line fails" || fail "malformed"
! vault_run METHOD=nope >/dev/null 2>&1 && ok "unknown method fails" || fail "unknown method"

echo "# auth/command"
RUN='echo "progress on stderr" >&2; jq -n "{CMD_TOKEN: \"cmd-secret\", CMD_NUM: 7}"' "$root/auth/command/command.sh" >"$RUNNER_TEMP/log"
[[ $(env_get CMD_TOKEN) == cmd-secret && $(env_get CMD_NUM) == 7 ]] && ok "command exports" || fail "command"
grep -qx '::add-mask::cmd-secret' "$RUNNER_TEMP/log" && ok "command values masked" || fail "command mask"
! RUN='echo not-json' "$root/auth/command/command.sh" >"$RUNNER_TEMP/log" 2>&1 && ok "non-JSON fails" || fail "non-JSON"
! grep -q not-json "$RUNNER_TEMP/log" && ok "rejected stdout not echoed" || fail "stdout echoed"
! RUN='exit 3' "$root/auth/command/command.sh" >/dev/null 2>&1 && ok "failing command fails" || fail "exit 3"
! RUN='echo "{\"A\":{\"nested\":1}}"' "$root/auth/command/command.sh" >/dev/null 2>&1 && ok "nested values refused" || fail "nested"

echo "# auth/cleanup"
"$root/auth/cleanup/cleanup.sh" >/dev/null
code=$(curl -s -o /dev/null -w '%{http_code}' -H "X-Vault-Token: $token" "$VAULT_ADDR/v1/auth/token/lookup-self")
[[ $code == 403 ]] && ok "token revoked" || fail "token still valid (HTTP $code)"
[[ -z $(env_get API_KEY) && -z $(env_get CMD_TOKEN) && -z $(env_get VAULT_TOKEN) ]] && ok "exported vars blanked" || fail "vars not blanked"
[[ ! -d $RUNNER_TEMP/ci-steps ]] && ok "state removed" || fail "state left"
admin GET auth/token/lookup-self >/dev/null && ok "caller-supplied token (method token) not revoked" || fail "root token revoked"

echo "# $pass passed"
