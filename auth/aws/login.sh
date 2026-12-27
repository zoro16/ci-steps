#!/usr/bin/env bash
# Assume ROLE with this job's OIDC token (lib/auth.sh) and put the credentials in the job's environment, masked, where
# the AWS CLI, SDKs and Terraform read them. auth/cleanup blanks them.
# Env: ROLE, REGION, SESSION, DURATION, AUDIENCE.
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/common.sh"
# shellcheck source=lib/auth.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/auth.sh"

aws_assume_role "${ROLE:-}" "${REGION:-}" "${SESSION:-ci-steps}" "${DURATION:-3600}" "${AUDIENCE:-sts.amazonaws.com}" || aws_refused
[[ -n $AWS_SECRET_ACCESS_KEY && -n $AWS_SESSION_TOKEN ]] || die "AWS STS answered without a complete set of credentials"
export_secret AWS_ACCESS_KEY_ID "$AWS_ACCESS_KEY_ID"
export_secret AWS_SECRET_ACCESS_KEY "$AWS_SECRET_ACCESS_KEY"
export_secret AWS_SESSION_TOKEN "$AWS_SESSION_TOKEN"
export_var AWS_REGION "$REGION"
export_var AWS_DEFAULT_REGION "$REGION"
{
  echo "aws-account-id=$AWS_ACCOUNT_ID"
  echo "authenticated-arn=$AWS_ASSUMED_ARN"
} >>"${GITHUB_OUTPUT:?}"
echo "Assumed $ROLE as $AWS_ASSUMED_ARN${AWS_EXPIRATION:+, until $AWS_EXPIRATION}"
