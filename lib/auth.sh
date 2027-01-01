# shellcheck shell=bash disable=SC2034 # sets variables (AWS_*, GCP_*, GKE_*, …) for the scripts that source it
# How ci-steps logs in to clouds and registries, in one place: this job's OIDC token (oidc_token, lib/common.sh) is
# exchanged over HTTPS for a short-lived credential. Every exchange ci-steps makes is in this file.
# - Secrets reach curl through 0600 files in the job's private state dir, never on a command line.
# - Responses land in a 0600 file and are never printed; errors show only the provider's error message.
# - A refusal names the claims the provider saw (sub, aud, environment), so its trust settings can be fixed.
# - Transport errors, 429 and 5xx are retried (5 tries, 1 2 4 8 s apart; AUTH_RETRY_DELAY sets the first wait).
# Source lib/common.sh first. Portable bash 3.2.

AUTH_STATUS='' AUTH_BODY=''

# auth_url URL WHAT: die unless URL is https:// without user info (http:// only for 127.0.0.1 or localhost, in tests).
auth_url() {
  local https='^https://[^/@?#[:space:]]+(/[^[:space:]]*)?$' local_http='^http://(127\.0\.0\.1|localhost)(:[0-9]+)?(/[^[:space:]]*)?$'
  [[ $1 =~ $https || $1 =~ $local_http ]] || die "$2 must be an https:// URL without user info, got '$1'"
}

# auth_file: print the path of a new empty 0600 file in the job's private state dir (auth_clean removes them).
auth_file() {
  local f
  f=$(mktemp "$(state_dir)/auth.XXXXXX") || die "could not create a file in $(state_dir)"
  chmod 600 "$f" && printf '%s' "$f"
}

# auth_clean: remove the files auth_file made. auth/cleanup removes the whole state dir at the end of the job anyway.
auth_clean() { rm -f "$(state_dir)"/auth.*; }

# auth_form KEY VALUE ...: a file with the pairs form-encoded (application/x-www-form-urlencoded). Values go through
# stdin (printf is a builtin), so they never show up in the process list.
auth_form() {
  local f sep=''
  f=$(auth_file)
  while [[ $# -ge 2 ]]; do
    printf '%s%s=%s' "$sep" "$1" "$(printf '%s' "$2" | jq -sRr @uri)" >>"$f"
    sep='&'
    shift 2
  done
  printf '%s' "$f"
}

# auth_json KEY VALUE ...: a file with a JSON object of string values; a KEY ending in [] makes a one-item array.
auth_json() {
  local f sep='{' key
  f=$(auth_file)
  while [[ $# -ge 2 ]]; do
    key=${1%\[\]}
    [[ $key =~ ^[A-Za-z_]+$ ]] || die "auth_json: bad key '$1'"
    if [[ $1 == *'[]' ]]; then
      printf '%s"%s":[%s]' "$sep" "$key" "$(printf '%s' "$2" | jq -sR .)" >>"$f"
    else
      printf '%s"%s":%s' "$sep" "$key" "$(printf '%s' "$2" | jq -sR .)" >>"$f"
    fi
    sep=','
    shift 2
  done
  if [[ $sep == '{' ]]; then printf '{}' >>"$f"; else printf '}' >>"$f"; fi
  printf '%s' "$f"
}

# auth_header 'Name: value': a file for curl -H @file, so a bearer token stays off the command line.
auth_header() {
  local f
  f=$(auth_file)
  printf '%s\n' "$1" >"$f"
  printf '%s' "$f"
}

# auth_request NAME URL [CURL ARGS...]: make the request, response body in $AUTH_BODY, HTTP status in $AUTH_STATUS
# (000: no response). Retries transport errors, 429 and 5xx, and a body matching AUTH_RETRY_BODY (a regex).
auth_request() {
  local name=$1 url=$2 try=1 delay=${AUTH_RETRY_DELAY:-1}
  shift 2
  auth_url "$url" "$name URL"
  AUTH_BODY=$(auth_file)
  while :; do
    AUTH_STATUS=$(curl -sS --proto '=https,http' --connect-timeout 10 --max-time 60 -o "$AUTH_BODY" -w '%{http_code}' \
      "$@" "$url") || AUTH_STATUS=000
    case $AUTH_STATUS in
      000 | 429 | 5[0-9][0-9]) ;;
      *) if [[ -z ${AUTH_RETRY_BODY:-} ]] || ! grep -qE "$AUTH_RETRY_BODY" "$AUTH_BODY"; then return 0; fi ;;
    esac
    [[ $try -lt 5 ]] || return 0
    echo "::notice::$name: HTTP $AUTH_STATUS, trying again in ${delay}s"
    sleep "$delay"
    try=$((try + 1)) delay=$((delay * 2))
  done
}

# auth_error: the provider's error message from a JSON error body (OAuth, Google, NuGet, crates.io, RubyGems shapes),
# on one line, at most 300 characters. Never the whole body.
auth_error() {
  jq -r '[.error_description, (.error | objects | .message), (.error | strings), .message,
          (.errors | arrays | .[0] | objects | .detail), .detail] | map(strings) | first // empty' "$AUTH_BODY" 2>/dev/null \
    | tr '\n' ' ' | cut -c1-300
}

# auth_claims: the non-secret claims of $OIDC_TOKEN (sub, aud, environment, job_workflow_ref), for error messages.
auth_claims() {
  local p
  [[ -n ${OIDC_TOKEN:-} ]] || { echo "(no OIDC token)"; return 0; }
  p=$(printf '%s' "$OIDC_TOKEN" | cut -d. -f2 | tr '_-' '/+')
  case $((${#p} % 4)) in 2) p="$p==" ;; 3) p="$p=" ;; esac
  printf '%s' "$p" | jq -Rr '@base64d | fromjson
    | "sub=\(.sub // "?"), aud=\(.aud // "?" | if type == "array" then join(",") else . end)"
      + (if .environment then ", environment=\(.environment)" else "" end)
      + (if .job_workflow_ref then ", job_workflow_ref=\(.job_workflow_ref)" else "" end)' 2>/dev/null \
    || echo "(its claims could not be read)"
}

# auth_refused PROVIDER WHY HINT: die with what the provider said and the claims it saw.
auth_refused() {
  auth_clean
  die "$1 refused this run's OIDC token: $2. The token's claims: $(auth_claims). $3"
}

# --- AWS ---------------------------------------------------------------------------------------------------------

AWS_ROLE_RE='^arn:aws(-[a-z]+)*:iam::[0-9]{12}:role/([A-Za-z0-9+=,.@_-]+/)*[A-Za-z0-9+=,.@_-]+$'
AWS_REGION_RE='^[a-z]{2}(-[a-z]+)+-[0-9]+$'

# xml_value TAG: the text of the first <TAG> in $AUTH_BODY, with XML's five escapes undone.
xml_value() {
  grep -oE "<$1>[^<]*</$1>" "$AUTH_BODY" | head -1 | sed -E "s#</?$1>##g; s/&lt;/</g; s/&gt;/>/g; s/&quot;/\"/g; s/&apos;/'/g; s/&amp;/\\&/g"
}

# aws_assume_role ROLE REGION SESSION DURATION AUDIENCE: STS AssumeRoleWithWebIdentity with this job's OIDC token
# (the call needs no AWS credentials). Success: returns 0 with AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY and
# AWS_SESSION_TOKEN (masked), AWS_EXPIRATION, AWS_ASSUMED_ARN and AWS_ACCOUNT_ID set in this shell, not exported.
# Refused: returns 1 with AWS_ERROR_CODE and AWS_ERROR. The endpoint is regional; AWS_ENDPOINT_URL_STS overrides it,
# as in the AWS SDKs.
aws_assume_role() {
  local role=$1 region=$2 session=$3 duration=$4 audience=${5:-sts.amazonaws.com} suffix endpoint form
  [[ $role =~ $AWS_ROLE_RE ]] || die "role must be an IAM role ARN such as arn:aws:iam::123456789012:role/deploy, got '$role'"
  [[ $region =~ $AWS_REGION_RE ]] || die "region must be an AWS region such as eu-central-1, got '$region'"
  [[ $session =~ ^[A-Za-z0-9+=,.@_-]{2,64}$ ]] || die "role-session-name must be 2 to 64 letters, digits or +=,.@_-, got '$session'"
  [[ $duration =~ ^[0-9]+$ ]] && [[ $duration -ge 900 && $duration -le 43200 ]] \
    || die "role-duration-seconds must be 900 to 43200, got '$duration'"
  case $role in arn:aws-cn:*) suffix=amazonaws.com.cn ;; *) suffix=amazonaws.com ;; esac
  endpoint=${AWS_ENDPOINT_URL_STS:-https://sts.$region.$suffix}
  oidc_token "$audience"
  form=$(auth_form Action AssumeRoleWithWebIdentity Version 2011-06-15 RoleArn "$role" RoleSessionName "$session" \
    DurationSeconds "$duration" WebIdentityToken "$OIDC_TOKEN")
  AUTH_RETRY_BODY='<Code>(Throttling|IDPCommunicationError|ServiceUnavailable|InternalFailure)</Code>' \
    auth_request "AWS STS" "${endpoint%/}/" -X POST -H 'Content-Type: application/x-www-form-urlencoded' \
    -H 'Accept: application/xml' --data-binary "@$form"
  AWS_ERROR_CODE='' AWS_ERROR=''
  if [[ $AUTH_STATUS == 200 ]] && grep -q '<AccessKeyId>' "$AUTH_BODY"; then
    AWS_ACCESS_KEY_ID=$(xml_value AccessKeyId) AWS_SECRET_ACCESS_KEY=$(xml_value SecretAccessKey)
    AWS_SESSION_TOKEN=$(xml_value SessionToken) AWS_EXPIRATION=$(xml_value Expiration) AWS_ASSUMED_ARN=$(xml_value Arn)
    AWS_ACCOUNT_ID=$(cut -d: -f5 <<<"$AWS_ASSUMED_ARN")
    mask "$AWS_ACCESS_KEY_ID"; mask "$AWS_SECRET_ACCESS_KEY"; mask "$AWS_SESSION_TOKEN"
    auth_clean
    return 0
  fi
  AWS_ERROR_CODE=$(xml_value Code)
  AWS_ERROR="HTTP $AUTH_STATUS${AWS_ERROR_CODE:+ $AWS_ERROR_CODE}$(m=$(xml_value Message); [[ -z $m ]] || printf ': %s' "$m")"
  auth_clean
  return 1
}

# aws_refused: die with a hint for AWS_ERROR_CODE (after aws_assume_role returned 1).
aws_refused() {
  local hint
  [[ $AUTH_STATUS != 000 ]] || die "could not reach AWS STS: check the region and the runner's network"
  case $AWS_ERROR_CODE in
    AccessDenied) hint="Check the role's trust policy: token.actions.githubusercontent.com:sub and :aud must match these claims." ;;
    InvalidIdentityToken) hint="The account needs GitHub's OIDC identity provider (token.actions.githubusercontent.com, audience sts.amazonaws.com)." ;;
    *) hint='' ;;
  esac
  auth_refused "AWS STS" "$AWS_ERROR" "$hint"
}

# --- Google Cloud ------------------------------------------------------------------------------------------------

GCP_PROVIDER_RE='^projects/[0-9]+/locations/global/workloadIdentityPools/[a-z0-9-]+/providers/[a-z0-9-]+$'
GCP_SA_RE='^[A-Za-z0-9._-]+@[A-Za-z0-9.-]+\.gserviceaccount\.com$'
GCP_SCOPE=https://www.googleapis.com/auth/cloud-platform

# gcp_credentials_file PROVIDER SERVICE_ACCOUNT FILE: write a Workload Identity Federation credentials file
# (external_account), which gcloud, the client libraries and Terraform read. They fetch a fresh OIDC token from the
# runner whenever they need one, so the file holds the runner's token-request credential: it is 0600 and belongs in
# the private state dir, never the workspace. CI_STEPS_GOOGLE_STS_URL and CI_STEPS_GOOGLE_IAMCREDENTIALS_URL
# override the endpoints (tests, private access).
gcp_credentials_file() {
  local provider=$1 sa=$2 file=$3 url sts iamc
  [[ $provider =~ $GCP_PROVIDER_RE ]] \
    || die "workload-identity-provider must be projects/<number>/locations/global/workloadIdentityPools/<pool>/providers/<provider>, got '$provider'"
  [[ -z $sa || $sa =~ $GCP_SA_RE ]] || die "service-account must be a service account email, got '$sa'"
  [[ -n ${ACTIONS_ID_TOKEN_REQUEST_URL:-} && -n ${ACTIONS_ID_TOKEN_REQUEST_TOKEN:-} ]] \
    || die "no OIDC token available: give the job 'permissions: id-token: write'; forked pull_request runs never get one"
  sts=${CI_STEPS_GOOGLE_STS_URL:-https://sts.googleapis.com/v1/token}
  iamc=${CI_STEPS_GOOGLE_IAMCREDENTIALS_URL:-https://iamcredentials.googleapis.com/v1}
  auth_url "$sts" "Google STS"
  auth_url "$iamc" "Google IAM Credentials"
  url="$ACTIONS_ID_TOKEN_REQUEST_URL&audience=$(printf '%s' "https://iam.googleapis.com/$provider" | jq -sRr @uri)"
  (umask 077 && : >"$file")
  # The request token comes in on stdin, so it is never on a command line.
  printf '%s' "$ACTIONS_ID_TOKEN_REQUEST_TOKEN" | jq -sR --arg aud "//iam.googleapis.com/$provider" --arg sts "$sts" \
    --arg url "$url" --arg imp "${sa:+$iamc/projects/-/serviceAccounts/$sa:generateAccessToken}" '{
      type: "external_account", audience: $aud, subject_token_type: "urn:ietf:params:oauth:token-type:jwt",
      token_url: $sts,
      credential_source: {url: $url, headers: {Authorization: ("Bearer " + .)},
                          format: {type: "json", subject_token_field_name: "value"}}
    } + (if $imp == "" then {} else {service_account_impersonation_url: $imp} end)' >"$file"
}

# gcp_access_token FILE: GCP_ACCESS_TOKEN (masked, about an hour), from the credentials file gcp_credentials_file
# wrote, the way the client libraries get one: a fresh OIDC token, Google STS, then the service account if it names one.
gcp_access_token() {
  local file=$1 hdr form imp body why
  [[ -f $file ]] || die "no Google credentials file at '$file': run auth/gcp first"
  hdr=$(auth_file)
  jq -r '.credential_source.headers.Authorization' "$file" | sed 's/^/Authorization: /' >"$hdr"
  auth_request "the runner's OIDC endpoint" "$(jq -r '.credential_source.url' "$file")" -H "@$hdr"
  OIDC_TOKEN=$(jq -r '.value // empty' "$AUTH_BODY" 2>/dev/null || true)
  [[ $AUTH_STATUS == 200 && -n $OIDC_TOKEN ]] || { auth_clean; die "the OIDC token request failed (HTTP $AUTH_STATUS)"; }
  mask "$OIDC_TOKEN"
  form=$(auth_form grant_type urn:ietf:params:oauth:grant-type:token-exchange \
    audience "$(jq -r .audience "$file")" scope "$GCP_SCOPE" \
    requested_token_type urn:ietf:params:oauth:token-type:access_token \
    subject_token_type urn:ietf:params:oauth:token-type:jwt subject_token "$OIDC_TOKEN")
  auth_request "Google STS" "$(jq -r .token_url "$file")" -X POST -H 'Content-Type: application/x-www-form-urlencoded' \
    --data-binary "@$form"
  GCP_ACCESS_TOKEN=$(jq -r '.access_token // empty' "$AUTH_BODY" 2>/dev/null || true)
  if [[ $AUTH_STATUS != 200 || -z $GCP_ACCESS_TOKEN ]]; then
    why="HTTP $AUTH_STATUS $(auth_error)"
    auth_refused "Google STS" "$why" "Check the workload identity provider's attribute condition and mapping against these claims."
  fi
  mask "$GCP_ACCESS_TOKEN"
  imp=$(jq -r '.service_account_impersonation_url // empty' "$file")
  if [[ -n $imp ]]; then
    hdr=$(auth_header "Authorization: Bearer $GCP_ACCESS_TOKEN")
    body=$(auth_json 'scope[]' "$GCP_SCOPE" lifetime 3600s)
    auth_request "Google IAM Credentials" "$imp" -X POST -H "@$hdr" -H 'Content-Type: application/json' --data-binary "@$body"
    GCP_ACCESS_TOKEN=$(jq -r '.accessToken // empty' "$AUTH_BODY" 2>/dev/null || true)
    if [[ $AUTH_STATUS != 200 || -z $GCP_ACCESS_TOKEN ]]; then
      why="HTTP $AUTH_STATUS $(auth_error)"
      auth_refused "Google IAM Credentials" "$why" \
        "The principal of these claims needs roles/iam.workloadIdentityUser on the service account ($(sed -E 's#.*/serviceAccounts/([^:]+):.*#\1#' <<<"$imp"))."
    fi
    mask "$GCP_ACCESS_TOKEN"
  fi
  auth_clean
}

# gke_cluster PROJECT LOCATION CLUSTER: GKE_ENDPOINT, GKE_CA (base64 PEM, empty for a DNS endpoint) of the cluster,
# with GCP_ACCESS_TOKEN (gcp_access_token first). CI_STEPS_GKE_URL overrides the API endpoint.
gke_cluster() {
  local project=$1 location=$2 cluster=$3 api=${CI_STEPS_GKE_URL:-https://container.googleapis.com/v1} hdr
  [[ $project =~ ^([a-z0-9.-]+:)?[a-z][a-z0-9-]{4,28}[a-z0-9]$ ]] || die "project must be a GCP project ID, got '$project'"
  [[ $location =~ ^[a-z]+-[a-z]+[0-9]+(-[a-z])?$ ]] || die "region must be a GCP region or zone such as europe-west1, got '$location'"
  [[ $cluster =~ ^[a-z]([-a-z0-9]{0,38}[a-z0-9])?$ ]] || die "cluster must be a GKE cluster name, got '$cluster'"
  hdr=$(auth_header "Authorization: Bearer $GCP_ACCESS_TOKEN")
  auth_request "GKE" "$api/projects/$project/locations/$location/clusters/$cluster" -H "@$hdr"
  GKE_ENDPOINT=$(jq -r '.endpoint // empty' "$AUTH_BODY" 2>/dev/null || true)
  [[ $AUTH_STATUS == 200 && -n $GKE_ENDPOINT ]] \
    || { local e; e=$(auth_error); auth_clean; die "could not read GKE cluster $project/$location/$cluster (HTTP $AUTH_STATUS${e:+: $e})"; }
  GKE_CA=$(jq -r '.masterAuth.clusterCaCertificate // empty' "$AUTH_BODY")
  # A DNS-based endpoint (*.gke.goog) serves a publicly trusted certificate.
  [[ $GKE_ENDPOINT != *.gke.goog ]] || GKE_CA=''
  auth_clean
}

# --- Azure -------------------------------------------------------------------------------------------------------

# azure_login CLIENT TENANT SUBSCRIPTION ALLOW_NO_SUBSCRIPTIONS AUDIENCE: az login as the app registration with this
# job's OIDC token as a federated credential. The Azure CLI takes that token only as an argument (as azure/login
# passes it too); it is short-lived and masked. Uses AZURE_CONFIG_DIR as set by the caller.
azure_login() {
  local client=$1 tenant=$2 sub=$3 allow=$4 audience=${5:-api://AzureADTokenExchange} out args
  command -v az >/dev/null || die "the Azure CLI (az) is not installed on this runner"
  oidc_token "$audience"
  az cloud set --name AzureCloud --only-show-errors >/dev/null 2>&1 || true
  args=(login --service-principal --username "$client" --tenant "$tenant" --federated-token "$OIDC_TOKEN" --output none --only-show-errors)
  [[ $allow != true ]] || args+=(--allow-no-subscriptions)
  if ! out=$(az "${args[@]}" 2>&1); then
    auth_refused "Entra ID" "$(grep -oE 'AADSTS[0-9]+[^.]*' <<<"$out" | head -1 | cut -c1-300)" \
      "Check the app registration's federated credential: issuer https://token.actions.githubusercontent.com, and a subject equal to sub."
  fi
  if [[ -n $sub ]]; then az account set --subscription "$sub" --only-show-errors || die "logged in, but subscription $sub is not available to $client"; fi
}

# --- Package registries (trusted publishing) ---------------------------------------------------------------------
# Each key is short-lived and goes only to the command that publishes; nothing is exported to the job.

AUTH_UA='User-Agent: ci-steps (https://github.com/zoro16/ci-steps)'

# nuget_api_key USER: NUGET_API_KEY (masked) from nuget.org trusted publishing. USER is the nuget.org profile name of
# the policy's creator. CI_STEPS_NUGET_TOKEN_URL overrides the endpoint.
nuget_api_key() {
  local user=$1 url=${CI_STEPS_NUGET_TOKEN_URL:-https://www.nuget.org/api/v2/token} hdr body hint called
  [[ -n $user ]] || die "trusted publishing to nuget.org needs user: the nuget.org profile name of whoever created the policy"
  oidc_token https://www.nuget.org
  hdr=$(auth_header "Authorization: Bearer $OIDC_TOKEN")
  body=$(auth_json username "$user" tokenType ApiKey)
  auth_request "nuget.org" "$url" -X POST -H "@$hdr" -H 'Content-Type: application/json' -H "$AUTH_UA" --data-binary "@$body"
  NUGET_API_KEY=$(jq -r '.apiKey // empty' "$AUTH_BODY" 2>/dev/null || true)
  if [[ $AUTH_STATUS != 200 || -z $NUGET_API_KEY ]]; then
    hint="Check the trusted publishing policy on nuget.org (owner, repository, workflow file) and that user is its creator's profile name."
    # nuget.org looks at job_workflow_ref, the file this job is written in, and wants it in the package's repository.
    called=$(auth_claims | sed -n 's/.*job_workflow_ref=\([^/]*\/[^/]*\)\/.*/\1/p')
    if [[ -n $called && -n ${GITHUB_REPOSITORY:-} && $called != "$GITHUB_REPOSITORY" ]]; then
      hint="nuget.org takes trusted publishing only from a workflow file in $GITHUB_REPOSITORY itself, and this job's is in $called (NuGet/NuGetGallery issue 11000). Use an API key (nuget-api-key), or release/nuget as a step of your own workflow: README, \"Trusted publishing\"."
    fi
    auth_refused "nuget.org" "HTTP $AUTH_STATUS $(auth_error)" "$hint"
  fi
  mask "$NUGET_API_KEY"
  auth_clean
}

# rubygems_api_key HOST [ROLE]: RUBYGEMS_API_KEY (masked) from RubyGems trusted publishing, or from an OIDC API key
# role (rg_oidc_akr_…) when ROLE is given.
rubygems_api_key() {
  local host=${1%/} role=${2:-} url body
  auth_url "$host" "host"
  if [[ -n $role ]]; then
    [[ $role =~ ^rg_oidc_akr_[A-Za-z0-9]+$ ]] || die "trusted-publisher-role must be a RubyGems OIDC role token (rg_oidc_akr_…), got '$role'"
    url="$host/api/v1/oidc/api_key_roles/$role/assume_role"
  else
    url="$host/api/v1/oidc/trusted_publisher/exchange_token"
  fi
  oidc_token rubygems.org
  body=$(auth_json jwt "$OIDC_TOKEN")
  auth_request "RubyGems" "$url" -X POST -H 'Content-Type: application/json' -H 'Accept: application/json' -H "$AUTH_UA" \
    --data-binary "@$body"
  RUBYGEMS_API_KEY=$(jq -r '.rubygems_api_key // empty' "$AUTH_BODY" 2>/dev/null || true)
  [[ $AUTH_STATUS == 20[01] && -n $RUBYGEMS_API_KEY ]] || auth_refused "RubyGems" "HTTP $AUTH_STATUS $(auth_error)" \
    "Check the gem's trusted publisher on $host (repository, workflow file, environment). Released by ruby.yml, the workflow file is ruby.yml of workflow repository zoro16/ci-steps: README, \"Trusted publishing\"."
  mask "$RUBYGEMS_API_KEY"
  auth_clean
}

# crates_io_token: CRATES_IO_TOKEN (masked) from crates.io trusted publishing; crates_io_revoke ends it early.
# CI_STEPS_CRATES_IO_URL overrides the registry (its host is the token's audience, as crates.io expects).
crates_io_token() {
  local url=${CI_STEPS_CRATES_IO_URL:-https://crates.io} body
  url=${url%/}
  auth_url "$url" "crates.io URL"
  oidc_token "$(sed -E 's#^https?://##; s#/.*##' <<<"$url")"
  body=$(auth_json jwt "$OIDC_TOKEN")
  auth_request "crates.io" "$url/api/v1/trusted_publishing/tokens" -X POST -H 'Content-Type: application/json' -H "$AUTH_UA" \
    --data-binary "@$body"
  CRATES_IO_TOKEN=$(jq -r '.token // empty' "$AUTH_BODY" 2>/dev/null || true)
  [[ $AUTH_STATUS == 200 && -n $CRATES_IO_TOKEN ]] || auth_refused "crates.io" "HTTP $AUTH_STATUS $(auth_error)" \
    "Check the crate's trusted publishing settings on crates.io (repository, workflow file, environment)."
  mask "$CRATES_IO_TOKEN"
  auth_clean
}

crates_io_revoke() {
  local url=${CI_STEPS_CRATES_IO_URL:-https://crates.io} hdr
  [[ -n ${CRATES_IO_TOKEN:-} ]] || return 0
  hdr=$(auth_header "Authorization: Bearer $CRATES_IO_TOKEN")
  auth_request "crates.io" "${url%/}/api/v1/trusted_publishing/tokens" -X DELETE -H "@$hdr" -H "$AUTH_UA"
  if [[ $AUTH_STATUS == 20[04] ]]; then echo "Revoked the crates.io token"; else echo "::warning::could not revoke the crates.io token (HTTP $AUTH_STATUS); it expires within 30 minutes"; fi
  CRATES_IO_TOKEN=''
  auth_clean
}
