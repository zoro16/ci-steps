#!/usr/bin/env bash
# Prove that APPLY_ROLE refuses this run: ask STS for it with this job's OIDC token (AssumeRoleWithWebIdentity needs
# no AWS credentials). A pull request or another branch gets its plans from PLAN_ROLE; if AWS would hand it the apply
# role too, the apply role's trust policy lets the pull request's code change infrastructure, whatever the workflow
# says: the run fails. Credentials STS returns are thrown away.
# Env: APPLY_ROLE, REGION, AUDIENCE; AWS_ENDPOINT_URL_STS overrides the endpoint (as in the AWS SDKs).
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/common.sh"

# shellcheck source=lib/auth.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/auth.sh"

[[ ${REGION:-} =~ $AWS_REGION_RE ]] || die "aws-region must be a region such as eu-central-1, got '${REGION:-}'"
ctx="${GITHUB_EVENT_NAME:-?} run on ${GITHUB_REF:-?}"
if aws_assume_role "$APPLY_ROLE" "$REGION" ci-steps-canary 900 "${AUDIENCE:-sts.amazonaws.com}"; then
  unset AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN
  die "apply-role $APPLY_ROLE accepted the OIDC token of this $ctx. Plans run the pull request's code, so it could apply: limit the role's trust policy (token.actions.githubusercontent.com:sub) to the branch that applies."
elif [[ $AWS_ERROR_CODE == AccessDenied ]]; then
  echo "apply-role refuses this $ctx, as it should"
else
  echo "::warning::could not check that apply-role refuses this $ctx (STS: $AWS_ERROR). Make sure its trust policy allows only the branch that applies."
fi
