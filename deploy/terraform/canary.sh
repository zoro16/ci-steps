#!/usr/bin/env bash
# Prove that APPLY_ROLE refuses this run: ask STS for it with this job's OIDC token (AssumeRoleWithWebIdentity needs
# no AWS credentials). A pull request or another branch gets its plans from PLAN_ROLE; if AWS would hand it the apply
# role too, the apply role's trust policy lets the pull request's code change infrastructure, whatever the workflow
# says: the run fails. Credentials STS returns are thrown away unread.
# Env: APPLY_ROLE, REGION, AUDIENCE; AWS_ENDPOINT_URL_STS overrides the endpoint (as in the AWS SDKs).
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/common.sh"

[[ ${REGION:-} =~ ^[a-z]{2}(-[a-z]+)+-[0-9]+$ ]] || die "aws-region must be a region such as eu-central-1, got '${REGION:-}'"
case $APPLY_ROLE in
  arn:aws-cn:*) suffix=amazonaws.com.cn ;;
  *) suffix=amazonaws.com ;;
esac
endpoint=${AWS_ENDPOINT_URL_STS:-https://sts.$REGION.$suffix}
oidc_token "${AUDIENCE:-sts.amazonaws.com}"
out=$(mktemp) && chmod 600 "$out"
trap 'rm -f "$out"' EXIT
status=$(curl -sS --max-time 30 --retry 2 -o "$out" -w '%{http_code}' -X POST "$endpoint/" \
  --data-urlencode 'Action=AssumeRoleWithWebIdentity' --data-urlencode 'Version=2011-06-15' \
  --data-urlencode "RoleArn=$APPLY_ROLE" --data-urlencode 'RoleSessionName=ci-steps-canary' \
  --data-urlencode 'DurationSeconds=900' --data-urlencode "WebIdentityToken=$OIDC_TOKEN") || status=000
code=$(grep -oE '<Code>[^<]+</Code>' "$out" | head -1 | sed -E 's/<\/?Code>//g' || true)
ctx="${GITHUB_EVENT_NAME:-?} run on ${GITHUB_REF:-?}"
if [[ $status == 200 ]] && grep -q '<Credentials>' "$out"; then
  die "apply-role $APPLY_ROLE accepted the OIDC token of this $ctx. Plans run the pull request's code, so it could apply: limit the role's trust policy (token.actions.githubusercontent.com:sub) to the branch that applies."
elif [[ $code == AccessDenied ]]; then
  echo "apply-role refuses this $ctx, as it should"
else
  echo "::warning::could not check that apply-role refuses this $ctx (STS: HTTP $status${code:+ $code}). Make sure its trust policy allows only the branch that applies."
fi
