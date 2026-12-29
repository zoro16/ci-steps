#!/usr/bin/env bash
# Oracle Cloud login: write an OCI config (outside the workspace) for the CLI, the SDKs and Terraform.
#   oidc:    the GitHub OIDC token is exchanged at the identity domain (RFC 8693, requested_token_type oci-upst) for a
#            UPST bound to an RSA key made here; the UPST and the key go in the config (security_token auth).
#   api-key: user, fingerprint and private key (api_key auth).
# The CLI is pointed at the config (OCI_CLI_CONFIG_FILE); Terraform and the SDKs read ~/.oci/config, which is linked to
# it when there is none (auth/cleanup removes the link; an existing ~/.oci/config is never touched).
# Env: METHOD, TENANCY, REGION, DOMAIN_URL, CLIENT_ID, CLIENT_SECRET, AUDIENCE, OCI_USER, FINGERPRINT, PRIVATE_KEY, PROFILE.
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/common.sh"
set -euo pipefail
command -v openssl >/dev/null || die "openssl not found"
METHOD=${METHOD:-oidc} PROFILE=${PROFILE:-DEFAULT}
[[ ${TENANCY:-} =~ ^ocid1\.tenancy\.[a-z0-9]+\.[a-z0-9-]*\.[a-z0-9]+$ ]] || die "tenancy must be a tenancy OCID (ocid1.tenancy.oc1..), not '${TENANCY:-}'"
[[ ${REGION:-} =~ ^[a-z]+(-[a-z]+)+-[0-9]+$ ]] || die "region must be a region identifier (eu-frankfurt-1), not '${REGION:-}'"
[[ $PROFILE =~ ^[A-Za-z0-9_.-]+$ ]] || die "profile '$PROFILE': letters, digits, _ . - only"
umask 077
dir=$(mktemp -d "$(state_dir)/oci.XXXXXX")
config=$dir/config key=$dir/key.pem

# fingerprint_of KEY_FILE: the OCI fingerprint of its public key (MD5 of the DER, aa:bb:..).
fingerprint_of() {
  openssl pkey -in "$1" -pubout -outform DER 2>/dev/null | openssl dgst -md5 -binary | od -An -v -tx1 | tr -d ' \n' | sed 's/../&:/g; s/:$//'
}

case $METHOD in
  oidc)
    [[ ${DOMAIN_URL:-} =~ ^https://[A-Za-z0-9.-]+(:[0-9]+)?/?$ ]] || die "domain-url must be the identity domain's https URL (https://idcs-<id>.identity.oraclecloud.com), not '${DOMAIN_URL:-}'"
    [[ -n ${CLIENT_ID:-} ]] || die "client-id is required for method oidc"
    [[ -n ${CLIENT_SECRET:-} ]] || die "client-secret is required for method oidc"
    oidc_token "${AUDIENCE:-}"
    openssl genrsa -out "$key" 2048 2>/dev/null || die "could not make an RSA key"
    # The public key goes in the request as base64 DER (the PEM body); the UPST then carries it as its jwk claim.
    pub=$(openssl pkey -in "$key" -pubout -outform DER | openssl base64 -A)
    # The client secret and the GitHub token go to curl in 0600 files, not on its command line.
    printf '%s' "$OIDC_TOKEN" >"$dir/subject" && printf '%s' "$pub" >"$dir/public"
    printf 'Authorization: Basic %s\n' "$(printf '%s:%s' "$CLIENT_ID" "$CLIENT_SECRET" | openssl base64 -A)" >"$dir/auth"
    url=${DOMAIN_URL%/}/oauth2/v1/token
    out=$(curl -sS --proto '=https' --max-redirs 0 --retry 3 --connect-timeout 10 -w '\n%{http_code}' -H "@$dir/auth" \
      -H 'Accept: application/json' --data-urlencode grant_type=urn:ietf:params:oauth:grant-type:token-exchange \
      --data-urlencode requested_token_type=urn:oci:token-type:oci-upst --data-urlencode "public_key@$dir/public" \
      --data-urlencode "subject_token@$dir/subject" --data-urlencode subject_token_type=jwt "$url") || die "cannot reach $url"
    rm -f "$dir/auth" "$dir/subject" "$dir/public"
    code=${out##*$'\n'} body=${out%$'\n'*}
    [[ $code == 2* ]] || die "token exchange at $url -> HTTP ${code:-000}: $(jq -c '{error, error_description} | with_entries(select(.value))' <<<"$body" 2>/dev/null || echo "${body:0:300}")"
    upst=$(jq -r '.token // .access_token // empty' <<<"$body" 2>/dev/null) || upst=''
    [[ $upst =~ ^[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]*$ ]] || die "the token exchange returned no UPST"
    mask "$upst"
    printf '%s' "$upst" >"$dir/token"
    fingerprint=$(fingerprint_of "$key")
    { echo "[$PROFILE]"; echo "tenancy=$TENANCY"; echo "region=$REGION"; echo "fingerprint=$fingerprint"
      echo "key_file=$key"; echo "security_token_file=$dir/token"; } >"$config"
    cli_auth=security_token tf_auth=SecurityToken
    claims=$(cut -d. -f2 <<<"$upst" | tr '_-' '/+')
    while ((${#claims} % 4)); do claims+='='; done
    who=$(openssl base64 -d -A <<<"$claims" 2>/dev/null | jq -r '[.sub // empty, (.exp // empty | todate)] | join(", until ")' 2>/dev/null) || who=''
    [[ -n $who ]] || who='the service user of the trust'
    echo "OCI session token for $who (tenancy $TENANCY, $REGION)" ;;
  api-key)
    [[ ${OCI_USER:-} =~ ^ocid1\.user\.[a-z0-9]+\.[a-z0-9-]*\.[a-z0-9]+$ ]] || die "user must be a user OCID (ocid1.user.oc1..), not '${OCI_USER:-}'"
    [[ ${PRIVATE_KEY:-} =~ -----BEGIN\ ([A-Z]+\ )?PRIVATE\ KEY----- ]] || die "private-key is required for method api-key (PEM)"
    [[ $PRIVATE_KEY != *ENCRYPTED* ]] || die "private-key has a passphrase: give it without one (it is a secret already)"
    printf '%s\n' "$PRIVATE_KEY" | tr -d '\r' >"$key"
    fingerprint=$(fingerprint_of "$key")
    [[ $fingerprint =~ ^([0-9a-f]{2}:){15}[0-9a-f]{2}$ ]] || die "private-key is not a key openssl can read"
    if [[ -n ${FINGERPRINT:-} && $FINGERPRINT != "$fingerprint" ]]; then
      die "fingerprint $FINGERPRINT is not this key's ($fingerprint): OCI would refuse every request"
    fi
    { echo "[$PROFILE]"; echo "user=$OCI_USER"; echo "tenancy=$TENANCY"; echo "region=$REGION"
      echo "fingerprint=$fingerprint"; echo "key_file=$key"; } >"$config"
    cli_auth=api_key tf_auth=ApiKey
    echo "OCI API key $fingerprint for $OCI_USER (tenancy $TENANCY, $REGION)" ;;
  *) die "unsupported method '$METHOD' (oidc|api-key)" ;;
esac

export_var OCI_CLI_CONFIG_FILE "$config"
export_var OCI_CLI_PROFILE "$PROFILE"
export_var OCI_CLI_AUTH "$cli_auth"
export_var OCI_CONFIG_FILE_PROFILE "$PROFILE"
export_var OCI_AUTH "$tf_auth"
# Terraform's SecurityToken auth wants the region from its own settings too, and takes the config from ~/.oci/config only.
export_var OCI_REGION "$REGION"
if [[ ! -e ~/.oci/config && ! -L ~/.oci/config ]]; then
  mkdir -p ~/.oci && chmod 700 ~/.oci
  ln -s "$config" ~/.oci/config
  printf '%s\n' "$HOME/.oci/config" >>"$(state_dir)/oci-links"
  echo "$HOME/.oci/config links to it, for Terraform and the SDKs"
else
  echo "::warning::~/.oci/config exists and is left alone: the OCI CLI uses this job's config (OCI_CLI_CONFIG_FILE), but Terraform and the SDKs read ~/.oci/config"
fi
echo "config-file=$config" >>"$GITHUB_OUTPUT"
