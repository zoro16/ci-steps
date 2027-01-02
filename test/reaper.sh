#!/usr/bin/env bash
# integration-test/aws-reaper against a fake aws (the session) and a fake aws-nuke (test/fixtures/reaper) that prints
# what aws-nuke v3 prints: the config it is given, its arguments, the outputs, and every refusal (aws-nuke never runs).
# AWS_NUKE_REAL=PATH: the real aws-nuke also parses each config written (explain-config, which needs no AWS session).
# shellcheck disable=SC2015 # "check && ok || bad": ok and bad always succeed, so only one of them runs
set -euo pipefail
cd "$(dirname "$0")/.."
root=$PWD
t=$(mktemp -d)
trap 'rm -rf "$t"' EXIT
n=0 checks=0
ok() { checks=$((checks + 1)); echo "✓ $1"; }
bad() { checks=$((checks + 1)); n=$((n + 1)); echo "✗ $1"; }

# reap SCENARIO VAR=VALUE...: run the action's script in a fresh job.
reap() {
  local s=$1; shift
  rm -rf "$t/fake" "$t/job" && mkdir -p "$t/fake" "$t/job" && : >"$t/job/out"
  env -i PATH="$root/test/fixtures/reaper:$PATH" RUNNER_TEMP="$t/job" GITHUB_OUTPUT="$t/job/out" GITHUB_STEP_SUMMARY="$t/job/summary" \
    FAKE="$t/fake" SCENARIO="$s" AWS_NUKE_BIN="$root/test/fixtures/reaper/aws-nuke" AWS_REGION=eu-central-1 \
    ACCOUNT_ID=123456789012 BLOCKLIST=210987654321 "$@" "$BASH" "$root/integration-test/aws-reaper/reap.sh" >"$t/job/log" 2>&1
}
said() { grep -qF -- "$1" "$t/job/log"; }
out() { sed -n "s/^$1=//p" "$t/job/out"; }
ran() { [[ -f $t/fake/args ]]; }
arg() { grep -qxF -- "$1" "$t/fake/args"; }
cfg() { jq -c "$1" "$t/fake/config.yaml"; }
expect_fail() { # NAME WANT SCENARIO VAR=VALUE...
  local name=$1 want=$2; shift 2
  if reap "$@"; then bad "$name: passed"
  elif ran; then bad "$name: aws-nuke ran"
  elif said "$want"; then ok "$name: refused ($(sed -n 's/^::error:://p' "$t/job/log" | head -1 | cut -c1-110))"
  else bad "$name: failed without '$want': $(tail -3 "$t/job/log")"; fi
}
real() { # NAME: the real aws-nuke reads the last config (when AWS_NUKE_REAL is set)
  [[ -n ${AWS_NUKE_REAL:-} ]] || return 0
  local x
  if x=$(env -i PATH="$PATH" HOME="$t" "$AWS_NUKE_REAL" explain-config --config "$t/fake/config.yaml" --account-id 123456789012 --with-filtered --with-excluded 2>&1) \
    && grep -q 'Filter Presets: *1$' <<<"$x" && grep -qx '  IAMRole' <<<"$x"; then ok "$1: the real aws-nuke reads the config"
  else bad "$1: the real aws-nuke: $(tail -3 <<<"$x")"; fi
  [[ -z ${2:-} ]] || { grep -qx "  $2" <<<"$x" && ok "$1: the real aws-nuke excludes $2" || bad "$1: the real aws-nuke does not exclude $2"; }
}

# --- a dry run, by default
if reap dry; then
  ok "dry run: passes"
  arg run && ! arg --no-dry-run && arg --no-prompt && arg --quiet && ok "dry run: no --no-dry-run" || bad "dry run args: $(tr '\n' ' ' <"$t/fake/args")"
  [[ $(out found) == 2 && $(out failed) == 0 ]] && ok "dry run: found 2, failed 0" || bad "dry run outputs: $(tr '\n' ' ' <"$t/job/out")"
  [[ $(cfg .blocklist) == '["210987654321"]' && $(cfg .regions) == '["eu-central-1","global"]' && $(cfg '.accounts | keys') == '["123456789012"]' ]] \
    && ok "dry run: the blocklist, AWS_REGION and global, only the sandbox account" || bad "dry run config: $(cfg .)"
  [[ $(cfg '.accounts."123456789012"') == '{"presets":["ci-steps"]}' ]] && ok "dry run: no excludes unless asked" || bad "account: $(cfg '.accounts')"
  f='.presets."ci-steps".filters'
  [[ $(cfg "$f.IAMRole") == '[{"property":"Name","value":"ci-sandbox-reaper"}]' ]] && ok "keeps the role it runs as" || bad "IAMRole: $(cfg "$f.IAMRole")"
  [[ $(cfg "$f.IAMRolePolicyAttachment[0]") == '{"property":"RoleName","value":"ci-sandbox-reaper"}' && $(cfg "$f.IAMRolePolicy[0]") == '{"property":"role:RoleName","value":"ci-sandbox-reaper"}' ]] \
    && ok "keeps that role's policies" || bad "policies: $(cfg "$f.IAMRolePolicyAttachment") $(cfg "$f.IAMRolePolicy")"
  [[ $(cfg "$f.IAMPolicy") == '[{"property":"ARN","value":"arn:aws:iam::123456789012:policy/reaper"}]' ]] && ok "keeps the account's own policy that role has" || bad "IAMPolicy: $(cfg "$f.IAMPolicy")"
  [[ $(cfg "$f.__global__") == '[{"property":"tag:ci-steps-keep","value":"true"}]' && $(cfg "[$f.IAMRolePolicy[1], $f.IAMRolePolicyAttachment[1]] | unique") == '[{"property":"tag:role:ci-steps-keep","value":"true"}]' ]] \
    && ok "keeps what is tagged ci-steps-keep=true, and a kept role's policies" || bad "tag filters: $(cfg "$f")"
  [[ $(cfg "$f.IAMOpenIDConnectProvider") == '[{"type":"contains","value":"token.actions.githubusercontent.com"}]' ]] && ok "keeps the GitHub OIDC provider" || bad "OIDC: $(cfg "$f.IAMOpenIDConnectProvider")"
  grep -qF '### aws-nuke on 123456789012 (dry run)' "$t/job/summary" && grep -qF 'global - IAMRole - tftest-runner - [Name: "tftest-runner"] - would remove after dependencies' "$t/job/summary" \
    && ok "dry run: the summary lists what would go" || bad "summary: $(cat "$t/job/summary")"
  real "dry run"
else bad "dry run: $(tail -3 "$t/job/log")"; fi

# --- keep lines, excludes, regions, another tag
keep=$'S3Bucket s3://acme-sandbox-tfstate\n  # the bootstrap roles\nIAMRole bootstrap-*\n\nS3Bucket s3://odd"name\\,}: [x'
if reap dry KEEP="$keep" EXCLUDE=$'ACMCertificate\nS3Bucket' REGIONS='eu-west-1 us-east-1' KEEP_TAG=team:keep; then
  f='.presets."ci-steps".filters'
  [[ $(cfg "$f.S3Bucket") == '[{"type":"exact","value":"s3://acme-sandbox-tfstate"},{"type":"exact","value":"s3://odd\"name\\,}: [x"}]' ]] \
    && ok "keep: exact names, any characters, quoted" || bad "S3Bucket: $(cfg "$f.S3Bucket")"
  [[ $(cfg "$f.IAMRole") == '[{"property":"Name","value":"ci-sandbox-reaper"},{"type":"glob","value":"bootstrap-*"}]' ]] && ok "keep: * is a glob" || bad "IAMRole: $(cfg "$f.IAMRole")"
  [[ $(cfg '.accounts."123456789012"."resource-types"') == '{"excludes":["ACMCertificate","S3Bucket"]}' && $(cfg .regions) == '["eu-west-1","us-east-1"]' ]] \
    && ok "exclude and regions as given" || bad "excludes/regions: $(cfg .)"
  [[ $(cfg "$f.__global__[0].property") == '"tag:team:keep"' ]] && ok "keep-tag as given" || bad "keep-tag: $(cfg "$f.__global__")"
  real "keep lines" S3Bucket
else bad "keep lines: $(tail -3 "$t/job/log")"; fi
reap none REGIONS=all && [[ $(cfg .regions) == '["all"]' && $(out found) == 0 ]] && ok "regions all; nothing to remove: found 0" || bad "none: $(tail -3 "$t/job/log")"

if reap many; then
  [[ $(out found) == 20000 && $(grep -c 'would remove$' "$t/job/summary") == 300 ]] && grep -qxF '... and 19700 more: see the log' "$t/job/summary" \
    && ok "20000 resources: the summary lists 300 and says how many more" || bad "many: found $(out found), $(grep -c 'would remove$' "$t/job/summary") listed"
else bad "20000 resources failed the run: $(tail -2 "$t/job/log")"; fi

# --- removing
if reap removed DRY_RUN=false; then
  arg --no-dry-run && arg --max-wait-retries && arg 240 && ok "dry-run false: --no-dry-run, a bounded wait" || bad "args: $(tr '\n' ' ' <"$t/fake/args")"
  [[ $(out found) == 2 && $(out failed) == 0 ]] && said 'Nuke complete: 0 failed, 9 skipped, 2 finished' && ok "removed: found 2, failed 0" || bad "removed outputs: $(tr '\n' ' ' <"$t/job/out")"
  grep -qF '(REMOVING)' "$t/job/summary" && [[ $(grep -c 'i-0abc.* - removed$' "$t/job/summary") == 1 ]] && ok "removed: the summary, each line once" || bad "summary: $(cat "$t/job/summary")"
else bad "removed: $(tail -3 "$t/job/log")"; fi
if reap failedrm DRY_RUN=false; then bad "a failed removal passed"
else
  [[ $(out failed) == 1 && $(out found) == 2 ]] && said '1 resource(s) could not be removed' && said 'DeleteConflict' \
    && ok "a failed removal fails, counting only the final failures" || bad "failedrm: $(out failed) $(tail -3 "$t/job/log")"
fi
# What could not be listed: named, and no clean account when nothing could be, or the session ended halfway.
if reap denied DRY_RUN=false && [[ $(out unlisted) == 'EC2Instance S3Bucket' ]] && said '::warning::aws-nuke could not list EC2Instance S3Bucket' && grep -qF '**Not listed**' "$t/job/summary"; then
  ok "types it can't list are named"; else bad "denied: $(out unlisted) $(tail -3 "$t/job/log")"; fi
! reap expired DRY_RUN=false && said 'session ended during the scan' && ok "a session that ends during the scan fails" || bad "expired: $(tail -2 "$t/job/log")"
! reap blind && said 'could list nothing' && ok "a role that can list nothing fails" || bad "blind: $(tail -2 "$t/job/log")"
reap none && [[ -z $(out unlisted) ]] && ! said '::warning' && ok "everything listed: no warning" || bad "none: $(tail -2 "$t/job/log")"
if reap abort; then bad "aws-nuke's own refusal passed"
else said 'aws-nuke failed (exit 1)' && said 'blocklisted' && ok "aws-nuke's own refusal fails the step, with its reason" || bad "abort: $(tail -3 "$t/job/log")"; fi

# --- refusals: aws-nuke never runs
expect_fail "account id" '12-digit' dry ACCOUNT_ID=12345
expect_fail "no blocklist" 'blocklist is empty' dry BLOCKLIST=' '
expect_fail "sandbox in the blocklist" 'is in the blocklist' dry BLOCKLIST=$'210987654321\n123456789012'
expect_fail "blocklist entry" "'prod' is not a 12-digit" dry BLOCKLIST='210987654321 prod'
expect_fail "blocklist glob" "'*' is not a 12-digit" dry BLOCKLIST='*'
expect_fail "session in another account" 'not the sandbox 123456789012' dry IDENT='{"Account": "210987654321", "Arn": "arn:aws:sts::210987654321:assumed-role/ci-sandbox-reaper/x"}'
expect_fail "an IAM user" 'not an assumed role' dry IDENT='{"Account": "123456789012", "Arn": "arn:aws:iam::123456789012:user/admin"}'
reap none POLICIES=denied && said "::warning::can't list the policies of role ci-sandbox-reaper" && [[ $(cfg "$f.IAMPolicy") == null ]] && ok "policies it may not list: a warning" || bad "policies denied: $(tail -3 "$t/job/log")"
expect_fail "no session" 'no AWS session' dry IDENT=none
expect_fail "region" "region 'eu-central' is not" dry REGIONS=eu-central
expect_fail "no region" "region '' is not" dry AWS_REGION=
expect_fail "keep: unknown type" "'S3Buckets' is not an aws-nuke resource type" dry KEEP='S3Buckets s3://x'
expect_fail "keep: a cloud-control name" "bad line 'AWS::S3::Bucket x'" dry KEEP='AWS::S3::Bucket x'
expect_fail "keep: no name" "bad line 'S3Bucket'" dry KEEP='S3Bucket'
expect_fail "exclude: unknown type" "exclude: 'Ec2Instance'" dry EXCLUDE=Ec2Instance
expect_fail "dry-run value" 'dry-run must be true or false' dry DRY_RUN=no
expect_fail "keep-tag" 'is not a tag key' dry KEEP_TAG='a b'

echo "$checks checks, $n failed"
[[ $n == 0 ]] && echo "all aws-reaper checks passed"
[[ $n == 0 ]]
