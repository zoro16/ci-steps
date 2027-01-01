#!/usr/bin/env bash
# The logins of lib/auth.sh (auth/aws, auth/gcp, auth/azure, auth/kubernetes gke, and the nuget.org, RubyGems and
# crates.io trusted publishing of the release actions) against a stub of each service (test/fixtures/auth/stub.py),
# with fakes for az and kubectl. Each script runs under the bash that runs this file: run it with /bin/bash on macOS
# to test bash 3.2.
# shellcheck disable=SC2016 # code for the scripts' own shell, in single quotes
set -euo pipefail
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
sh=$BASH
work=$(mktemp -d)
port=$(python3 -I -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')
python3 -I "$root/test/fixtures/auth/stub.py" "$port" >"$work/stub.out" 2>&1 &
pid=$!
# shellcheck disable=SC2154 # rc is assigned inside the trap
trap 'rc=$?; kill $pid 2>/dev/null; wait $pid 2>/dev/null || true; rm -rf "$work"; exit $rc' EXIT
api=http://127.0.0.1:$port
for _ in $(seq 1 50); do curl -fsS "$api/_calls" >/dev/null 2>&1 && break; sleep 0.1; done
fails=0
pass() { echo "ok: $*"; }
fail() { echo "FAIL: $*"; fails=$((fails + 1)); }
calls() { curl -fsS "$api/_calls" | jq -r "$1"; }
log() { tail -3 "$work/log" | tr '\n' ' '; }

# Fakes: az records its arguments (the federated token only as the audience it was minted for) and AZURE_CONFIG_DIR;
# kubectl answers what auth/kubernetes asks of it from the kubeconfig.
mkdir -p "$work/bin"
cat >"$work/bin/az" <<'EOF'
#!/usr/bin/env bash
out=()
while [[ $# -gt 0 ]]; do
  if [[ $1 == --federated-token ]]; then
    p=$(printf '%s' "$2" | cut -d. -f2 | tr '_-' '/+'); case $((${#p} % 4)) in 2) p="$p==" ;; 3) p="$p=" ;; esac
    out+=("--federated-token" "aud:$(printf '%s' "$p" | jq -Rr '@base64d | fromjson | .aud')"); shift 2
  else out+=("$1"); shift; fi
done
echo "az ${out[*]} config=${AZURE_CONFIG_DIR:-}" >>"$AZ_CALLS"
case "${out[*]}" in
  *"--username 00000000-0000-0000-0000-00000000dead"*)
    echo "ERROR: AADSTS700213: No matching federated identity record found for presented assertion subject 'repo:o/r:ref:refs/heads/main'. Check your federated identity credential Subject, Audience and Issuer against the presented assertion. do-not-print" >&2
    exit 1 ;;
  "account set --subscription 99999999-9999-9999-9999-999999999999"*) echo "ERROR: The subscription could not be found." >&2; exit 1 ;;
esac
EOF
cat >"$work/bin/kubectl" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  "config current-context") jq -r '."current-context"' "$KUBECONFIG" ;;
  "version -o json") echo '{}' ;;
  "config view --minify -o jsonpath="*) jq -r '.clusters[0].cluster.server' "$KUBECONFIG" ;;
  "config set-context --current --namespace="*) echo "${4#--namespace=}" >"$KUBECONFIG.ns" ;;
  *) echo "kubectl fake: unexpected $*" >&2; exit 1 ;;
esac
EOF
chmod +x "$work/bin/az" "$work/bin/kubectl"

# run NAME=VALUE... -- SCRIPT|-c CODE: run SCRIPT (or CODE after sourcing lib/common.sh and lib/auth.sh) in a clean
# environment like a runner's, output in $work/log. Each run gets a new RUNNER_TEMP, GITHUB_ENV and GITHUB_OUTPUT.
run() {
  local vars=()
  while [[ $1 != -- ]]; do vars+=("$1"); shift; done
  shift
  rt=$(mktemp -d "$work/rt.XXXXXX")
  : >"$rt/env"; : >"$rt/out"
  local base=(PATH="$work/bin:$PATH" HOME="$rt" RUNNER_TEMP="$rt" GITHUB_ENV="$rt/env" GITHUB_OUTPUT="$rt/out"
    CI_STEPS_NO_JQ_FETCH=1 AUTH_RETRY_DELAY=0 AZ_CALLS="$work/az.calls"
    ACTIONS_ID_TOKEN_REQUEST_URL="$api/oidc?api-version=2.0" ACTIONS_ID_TOKEN_REQUEST_TOKEN=req-token)
  if [[ $1 == -c ]]; then
    env -i "${base[@]}" ${vars[@]+"${vars[@]}"} "$sh" -c \
      "source '$root/lib/common.sh'; source '$root/lib/auth.sh'; $2" >"$work/log" 2>&1
  else
    env -i "${base[@]}" ${vars[@]+"${vars[@]}"} "$sh" "$root/$1" >"$work/log" 2>&1
  fi
}
# env_get NAME: the last value written for NAME in this run's GITHUB_ENV (NAME<<DELIM and NAME=value forms).
env_get() {
  awk -v n="$1" 'd != "" { if ($0 == d) { d = ""; v = buf; buf = "" } else buf = buf (buf == "" ? "" : "\n") $0; next }
    index($0, n "<<") == 1 { d = substr($0, length(n) + 3); buf = ""; next }
    index($0, n "=") == 1 { v = substr($0, length(n) + 2) } END { printf "%s", v }' "$rt/env"
}
out_get() { sed -n "s/^$1=//p" "$rt/out" | tail -1; }
# clean: no stub error body ("do-not-print"), no request token, and SECRETS (a regex) only in ::add-mask:: lines.
clean() {
  ! grep -q 'do-not-print\|req-token' "$work/log" && { [[ -z ${1:-} ]] || ! grep -v '^::add-mask::' "$work/log" | grep -E "$1" >/dev/null; }
}
# No exchange file is left behind in the state dir.
tidy() { local f; for f in "$rt"/ci-steps/auth.* "$rt"/ci-steps/oidc.*; do [[ ! -e $f ]] || return 1; done; }
# mode PATH MODE: PATH has exactly that octal mode (find -perm works alike in GNU and BSD find).
mode() { [[ -n $(find "$1" -prune -perm "$2") ]]; }
n_calls() { calls "[.[] | select(.path | test(\"$1\"))] | length"; }

echo "== aws"
R=arn:aws:iam::123456789012:role
aws=(REGION=eu-central-1 "AWS_ENDPOINT_URL_STS=$api/aws")
if run "${aws[@]}" ROLE=$R/ok -- auth/aws/login.sh \
  && [[ $(env_get AWS_ACCESS_KEY_ID) == ASIATESTKEY && $(env_get AWS_SECRET_ACCESS_KEY) == 'secret+/key=' ]] \
  && [[ $(env_get AWS_SESSION_TOKEN) == 'session+/token==' && $(env_get AWS_REGION) == eu-central-1 && $(env_get AWS_DEFAULT_REGION) == eu-central-1 ]] \
  && [[ $(out_get aws-account-id) == 123456789012 && $(out_get authenticated-arn) == arn:aws:sts::123456789012:assumed-role/ok/ci-steps ]] \
  && grep -qx 'AWS_SESSION_TOKEN' "$rt/ci-steps/exported" && grep -qx '::add-mask::session+/token==' "$work/log" \
  && [[ $(calls '[.[] | select(.path == "/aws/")][-1].body | [.RoleSessionName, .DurationSeconds, .RoleArn] | join(" ")') == "ci-steps 3600 $R/ok" ]] \
  && clean 'secret\+/key=|session\+/token==' && tidy; then
  pass "aws: the credentials are exported masked, with the region, the account and the session ARN as outputs"
else fail "aws: $(log)"; fi
before=$(n_calls '^/aws/$')
if run "${aws[@]}" ROLE=$R/throttle SESSION=deploy DURATION=900 -- auth/aws/login.sh \
  && [[ $(($(n_calls '^/aws/$') - before)) == 3 ]] && grep -q 'HTTP 400, trying again' "$work/log" \
  && [[ $(out_get authenticated-arn) == arn:aws:sts::123456789012:assumed-role/throttle/deploy ]]; then
  pass "aws: STS throttling is retried"
else fail "aws throttle: $(log)"; fi
if ! run "${aws[@]}" ROLE=$R/other -- auth/aws/login.sh \
  && grep -q "AWS STS refused this run's OIDC token: HTTP 403 AccessDenied: Not authorized to perform sts:AssumeRoleWithWebIdentity" "$work/log" \
  && grep -q 'sub=repo:o/r:ref:refs/heads/main, aud=sts.amazonaws.com, environment=prod' "$work/log" \
  && grep -q 'trust policy' "$work/log" && [[ ! -s $rt/env ]] && clean && tidy; then
  pass "aws: a refusal names the token's claims and the trust policy, and exports nothing"
else fail "aws denied: $(log)"; fi
before=$(n_calls '^/aws/$')
bad_ok=true
for args in "ROLE=arn:aws:iam::12345:role/x" "ROLE=$R/ok REGION=Europe" "ROLE=$R/ok DURATION=60" "ROLE=$R/ok SESSION=a" \
  "ROLE=$R/ok AWS_ENDPOINT_URL_STS=http://sts.example.com" "ROLE=$R/ok AWS_ENDPOINT_URL_STS=https://user@sts.example.com"; do
  read -r -a a <<<"$args"
  if run "${aws[@]}" "${a[@]}" -- auth/aws/login.sh || ! grep -q '::error::' "$work/log"; then bad_ok=false; echo "  accepted: $args"; fi
done
if $bad_ok && [[ $(n_calls '^/aws/$') == "$before" ]]; then pass "aws: a bad role, region, duration, session or endpoint is refused before any request"
else fail "aws: bad inputs"; fi
if ! run REGION=eu-central-1 AWS_ENDPOINT_URL_STS=http://127.0.0.1:9 ROLE=$R/ok -- auth/aws/login.sh \
  && grep -q 'could not reach AWS STS' "$work/log" && [[ $(grep -c 'HTTP 000, trying again' "$work/log") == 4 ]]; then
  pass "aws: an unreachable STS is tried 5 times, then named"
else fail "aws unreachable: $(log)"; fi
if ! run "${aws[@]}" APPLY_ROLE=$R/broken -- deploy/terraform/canary.sh 2>/dev/null; then fail "canary: an STS error failed the run: $(log)"
elif grep -q '::warning::could not check' "$work/log" && grep -q 'HTTP 500 InternalFailure' "$work/log"; then
  pass "canary: an STS 5xx is retried, then a warning"
else fail "canary broken: $(log)"; fi

echo "== gcp"
P=projects/123/locations/global/workloadIdentityPools/pool/providers/gh
gcp=("CI_STEPS_GOOGLE_STS_URL=$api/google/sts" "CI_STEPS_GOOGLE_IAMCREDENTIALS_URL=$api/google/iamc")
if run "${gcp[@]}" PROVIDER=$P SERVICE_ACCOUNT=deploy@web-prod-1.iam.gserviceaccount.com -- auth/gcp/login.sh \
  && f=$rt/ci-steps/gcp-credentials.json && [[ $(env_get GOOGLE_APPLICATION_CREDENTIALS) == "$f" ]] \
  && [[ $(env_get CLOUDSDK_AUTH_CREDENTIAL_FILE_OVERRIDE) == "$f" && $(env_get GOOGLE_GHA_CREDS_PATH) == "$f" ]] \
  && [[ $(env_get CLOUDSDK_CORE_PROJECT) == web-prod-1 && $(env_get GOOGLE_CLOUD_PROJECT) == web-prod-1 ]] \
  && mode "$f" 600 \
  && jq -e --arg p "$P" --arg api "$api" '.type == "external_account" and .audience == "//iam.googleapis.com/" + $p
       and .token_url == $api + "/google/sts" and .credential_source.headers.Authorization == "Bearer req-token"
       and .credential_source.url == $api + "/oidc?api-version=2.0&audience=https%3A%2F%2Fiam.googleapis.com%2F" + ($p | @uri)
       and .credential_source.format == {type: "json", subject_token_field_name: "value"}
       and .service_account_impersonation_url == $api + "/google/iamc/projects/-/serviceAccounts/deploy@web-prod-1.iam.gserviceaccount.com:generateAccessToken"' "$f" >/dev/null \
  && [[ $(calls '[.[] | select(.path | test("generateAccessToken"))][-1].bearer') == federated-token ]] \
  && clean 'federated-token|sa-token' && tidy; then
  pass "gcp: a private 0600 credentials file, checked with Google, the project from the service account"
else fail "gcp: $(log) $(cat "$rt/env")"; fi
cred=$rt/ci-steps/gcp-credentials.json
if run "${gcp[@]}" PROVIDER=$P PROJECT_ID=other-proj -- auth/gcp/login.sh \
  && ! jq -e 'has("service_account_impersonation_url")' "$rt/ci-steps/gcp-credentials.json" >/dev/null \
  && [[ $(env_get GCP_PROJECT) == other-proj ]]; then
  pass "gcp: without a service account, direct federation and project-id"
else fail "gcp direct: $(log)"; fi
if ! run "${gcp[@]}" PROVIDER=${P%gh}other -- auth/gcp/login.sh && grep -q 'Google STS refused' "$work/log" \
  && grep -q 'The target service indicated by the "audience" parameters is invalid' "$work/log" \
  && grep -q 'attribute condition' "$work/log" && [[ ! -s $rt/env ]] && clean; then
  pass "gcp: a refusal by Google STS is shown with Google's message and fails before exporting"
else fail "gcp sts denied: $(log)"; fi
if ! run "${gcp[@]}" PROVIDER=$P SERVICE_ACCOUNT=denied@web-prod-1.iam.gserviceaccount.com -- auth/gcp/login.sh \
  && grep -q "Google IAM Credentials refused this run's OIDC token: HTTP 403 Permission 'iam.serviceAccounts.getAccessToken' denied" "$work/log" \
  && grep -q 'roles/iam.workloadIdentityUser on the service account (denied@web-prod-1.iam.gserviceaccount.com)' "$work/log" && clean; then
  pass "gcp: a service account the provider may not use is named, with the role to grant"
else fail "gcp sa denied: $(log)"; fi
bad_ok=true
for args in "PROVIDER=pool/gh" "PROVIDER=$P SERVICE_ACCOUNT=someone@example.com" "PROVIDER=$P CI_STEPS_GOOGLE_STS_URL=http://sts.example.com/v1/token"; do
  read -r -a a <<<"$args"
  if run "${gcp[@]}" "${a[@]}" -- auth/gcp/login.sh || ! grep -q '::error::' "$work/log"; then bad_ok=false; echo "  accepted: $args"; fi
done
if $bad_ok; then pass "gcp: a bad provider, service account or endpoint is refused"; else fail "gcp: bad inputs"; fi

echo "== gke"
gke=("${gcp[@]}" "CI_STEPS_GKE_URL=$api/gke" METHOD=gke "GOOGLE_APPLICATION_CREDENTIALS=$cred" KUBECTL_VERSION=v1.38.0 NAMESPACE=web)
if run "${gke[@]}" CLUSTER=web REGION=europe-west1 PROJECT=web-prod-1 -- auth/kubernetes/kubernetes.sh \
  && kc=$rt/ci-steps/kubeconfig && [[ $(env_get KUBECONFIG) == "$kc" && $(out_get context) == gke_web-prod-1_europe-west1_web ]] \
  && mode "$kc" 600 && [[ $(cat "$kc.ns") == web ]] \
  && jq -e '.clusters[0].cluster.server == "https://203.0.113.10" and (.clusters[0].cluster."certificate-authority-data" | @base64d | test("BEGIN CERTIFICATE"))
       and .users[0].user.token == "sa-token" and .contexts[0].context == {cluster: "gke_web-prod-1_europe-west1_web", user: "gke_web-prod-1_europe-west1_web"}' "$kc" >/dev/null \
  && [[ $(calls '[.[] | select(.path | startswith("/gke/"))][-1] | [.path, .bearer] | join(" ")') == "/gke/projects/web-prod-1/locations/europe-west1/clusters/web sa-token" ]] \
  && clean 'sa-token|federated-token'; then
  pass "gke: a private kubeconfig from the GKE API, with the impersonated token"
else fail "gke: $(log)"; fi
if ! run "${gke[@]}" CLUSTER=nope REGION=europe-west1 PROJECT=web-prod-1 -- auth/kubernetes/kubernetes.sh \
  && grep -q 'could not read GKE cluster web-prod-1/europe-west1/nope (HTTP 404: Not found' "$work/log"; then
  pass "gke: a missing cluster is named"
else fail "gke missing: $(log)"; fi
if ! run "${gke[@]}" CLUSTER=web REGION=europe-west1 -- auth/kubernetes/kubernetes.sh && grep -q 'needs project' "$work/log" \
  && run "${gke[@]}" CLUSTER=web REGION=europe-west1 CLOUDSDK_CORE_PROJECT=web-prod-1 -- auth/kubernetes/kubernetes.sh; then
  pass "gke: the project comes from auth/gcp when not given"
else fail "gke project: $(log)"; fi

echo "== azure"
C=11111111-2222-3333-4444-555555555555 T=66666666-7777-8888-9999-000000000000 S=aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee
: >"$work/az.calls"
if run CLIENT_ID=$C TENANT_ID=$T SUBSCRIPTION_ID=$S -- auth/azure/login.sh \
  && d=$rt/ci-steps/azure-cli && [[ -f $rt/ci-steps/azure ]] && [[ $(env_get AZURE_CONFIG_DIR) == "$d" ]] && mode "$d" 700 \
  && [[ $(env_get ARM_CLIENT_ID) == "$C" && $(env_get ARM_TENANT_ID) == "$T" && $(env_get ARM_SUBSCRIPTION_ID) == "$S" && $(env_get ARM_USE_OIDC) == true ]] \
  && grep -qx "az login --service-principal --username $C --tenant $T --federated-token aud:api://AzureADTokenExchange --output none --only-show-errors config=$d" "$work/az.calls" \
  && grep -qx "az account set --subscription $S --only-show-errors config=$d" "$work/az.calls" && clean; then
  pass "azure: az login with a federated token for api://AzureADTokenExchange, in a private AZURE_CONFIG_DIR, and ARM_*"
else fail "azure: $(log) $(cat "$work/az.calls")"; fi
if run CLIENT_ID=$C TENANT_ID=$T ALLOW_NO_SUBSCRIPTIONS=true -- auth/azure/login.sh \
  && last=$(tail -1 "$work/az.calls") && [[ $last == *--allow-no-subscriptions* && $last != *'account set'* ]]; then
  pass "azure: allow-no-subscriptions"
else fail "azure no sub: $(log)"; fi
if ! run CLIENT_ID=00000000-0000-0000-0000-00000000dead TENANT_ID=$T SUBSCRIPTION_ID=$S -- auth/azure/login.sh \
  && grep -q "Entra ID refused this run's OIDC token: AADSTS700213: No matching federated identity record found" "$work/log" \
  && grep -q 'sub=repo:o/r:ref:refs/heads/main, aud=api://AzureADTokenExchange' "$work/log" && [[ ! -s $rt/env ]] && clean; then
  pass "azure: a refusal shows the AADSTS error and the claims, not az's whole output"
else fail "azure denied: $(log)"; fi
# After a failed login nothing was exported: the cleanup must still not reach the runner user's own ~/.azure.
: >"$work/az.calls"; d=$rt/ci-steps/azure-cli
if [[ -f $rt/ci-steps/azure ]] && env -u AZURE_CONFIG_DIR PATH="$work/bin:$PATH" AZ_CALLS="$work/az.calls" RUNNER_TEMP="$rt" GITHUB_ENV="$rt/env" "$root/auth/cleanup/cleanup.sh" >"$work/log" 2>&1 \
  && [[ $(cat "$work/az.calls") == "az logout config=$d"$'\n'"az account clear config=$d" ]]; then
  pass "azure: the cleanup logs out of the job's own login only"
else fail "azure cleanup: $(log) $(cat "$work/az.calls")"; fi
bad_ok=true
for args in "CLIENT_ID=$C TENANT_ID=$T" "CLIENT_ID=nope TENANT_ID=$T SUBSCRIPTION_ID=$S" "CLIENT_ID=$C TENANT_ID=$T ALLOW_NO_SUBSCRIPTIONS=yes" \
  "CLIENT_ID=$C TENANT_ID=$T SUBSCRIPTION_ID=99999999-9999-9999-9999-999999999999"; do
  read -r -a a <<<"$args"
  if run "${a[@]}" -- auth/azure/login.sh || ! grep -q '::error::' "$work/log"; then bad_ok=false; echo "  accepted: $args"; fi
done
if $bad_ok; then pass "azure: no subscription, a bad GUID or flag, or a subscription the app can't use fails"; else fail "azure: bad inputs"; fi

echo "== registries"
if run "CI_STEPS_NUGET_TOKEN_URL=$api/nuget/token" -- -c 'nuget_api_key someone; echo "key=$NUGET_API_KEY"' \
  && grep -qx 'key=nuget-key' "$work/log" && grep -qx '::add-mask::nuget-key' "$work/log" \
  && [[ $(calls '[.[] | select(.path == "/nuget/token")][-1] | [.body.username, .body.tokenType, (.ua | test("^ci-steps"))] | map(tostring) | join(" ")') == "someone ApiKey true" ]] && tidy; then
  pass "nuget: trusted publishing gives a masked key"
else fail "nuget: $(log)"; fi
if ! run "CI_STEPS_NUGET_TOKEN_URL=$api/nuget/token" -- -c 'nuget_api_key wrong' \
  && grep -q "nuget.org refused this run's OIDC token: HTTP 401 No matching trust policy owned by user 'wrong'" "$work/log" && clean \
  && ! run -- -c 'nuget_api_key ""' && grep -q 'needs user' "$work/log"; then
  pass "nuget: a refusal shows nuget.org's message; no user is an error"
else fail "nuget denied: $(log)"; fi
if ! run GITHUB_REPOSITORY=o/r "CI_STEPS_NUGET_TOKEN_URL=$api/nuget/token" -- -c 'nuget_api_key wrong' && grep -q "only from a workflow file in o/r itself, and this job's is in zoro16/ci-steps" "$work/log" \
  && ! run GITHUB_REPOSITORY=zoro16/ci-steps "CI_STEPS_NUGET_TOKEN_URL=$api/nuget/token" -- -c 'nuget_api_key wrong' && grep -q 'Check the trusted publishing policy' "$work/log"; then
  pass "nuget: refused in a workflow of another repository, says why"
else fail "nuget, called workflow: $(log)"; fi
if run -- -c "rubygems_api_key $api/rubygems; echo \"key=\$RUBYGEMS_API_KEY\"" && grep -qx 'key=rg-key' "$work/log" \
  && [[ $(calls '[.[] | select(.path | startswith("/rubygems/"))][-1].path') == /rubygems/api/v1/oidc/trusted_publisher/exchange_token ]] \
  && run -- -c "rubygems_api_key $api/rubygems/ rg_oidc_akr_good; echo \"key=\$RUBYGEMS_API_KEY\"" && grep -qx 'key=rg-key' "$work/log" \
  && [[ $(calls '[.[] | select(.path | startswith("/rubygems/"))][-1].path') == /rubygems/api/v1/oidc/api_key_roles/rg_oidc_akr_good/assume_role ]]; then
  pass "rubygems: a trusted publisher, or an OIDC API key role"
else fail "rubygems: $(log)"; fi
if ! run -- -c "rubygems_api_key $api/rubygems rg_oidc_akr_other" && grep -q 'RubyGems refused .*HTTP 404 No valid role found' "$work/log" && clean \
  && ! run -- -c "rubygems_api_key $api/rubygems ../../evil" && grep -q 'must be a RubyGems OIDC role' "$work/log"; then
  pass "rubygems: an unknown role is refused; a role that isn't one is an error"
else fail "rubygems denied: $(log)"; fi
before=$(n_calls '^/crates/')
if run "CI_STEPS_CRATES_IO_URL=$api/crates" -- -c 'crates_io_token; echo "token=$CRATES_IO_TOKEN"; crates_io_revoke' \
  && grep -qx 'token=cio-token' "$work/log" && grep -q 'Revoked the crates.io token' "$work/log" \
  && [[ $(calls "[.[] | select(.path | startswith(\"/crates/\"))][$before:] | map(.method + \" \" + (.bearer // \"-\")) | join(\",\")") == "POST -,DELETE cio-token" ]] && tidy; then
  pass "crates.io: a token for the registry's audience, revoked after use"
else fail "crates.io: $(log)"; fi
if ! run "CI_STEPS_CRATES_IO_URL=http://127.0.0.1:$port/crates/" ACTIONS_ID_TOKEN_REQUEST_URL="$api/oidc?x=1" -- -c 'oidc_token(){ OIDC_TOKEN=a.e30.c; }; crates_io_token' \
  && grep -q "crates.io refused this run's OIDC token: HTTP 400 No Trusted Publishing config found for repository" "$work/log" && clean; then
  pass "crates.io: a refusal shows crates.io's message"
else fail "crates.io denied: $(log)"; fi

echo "== oidc"
if ! run ACTIONS_ID_TOKEN_REQUEST_URL= -- -c 'oidc_token x' && grep -q "permissions: id-token: write" "$work/log" \
  && ! run ACTIONS_ID_TOKEN_REQUEST_TOKEN=wrong -- -c 'oidc_token x' && grep -q 'returned no token' "$work/log" && tidy; then
  pass "oidc: no token permission, or a rejected request token, is an error naming the fix"
else fail "oidc: $(log)"; fi

echo
if [[ $fails -gt 0 ]]; then echo "$fails check(s) failed"; exit 1; fi
echo "all login checks passed"
