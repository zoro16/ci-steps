#!/usr/bin/env bash
# The reviewed plan of TARGET for the commit being applied (GITHUB_SHA, on the branch that applies): the pull request
# that was merged as this commit, approved by someone other than its author on its last commit, and the plan id in the
# plan comment this bot wrote for that last commit. Anything missing: nothing is applied.
# Outputs: plan-id, pr-number. GitHub only.
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/common.sh"
# shellcheck source=deploy/terraform/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

[[ $(forge) == github ]] || die "plan-id: reviewed reads GitHub pull requests; on Forgejo pass the plan id"
: "${TARGET:?}" "${GITHUB_REPOSITORY:?}" "${GITHUB_SHA:?}"
repo=$GITHUB_REPOSITORY sha=$GITHUB_SHA
manual="Nothing was applied. Plan and apply $TARGET by hand (workflow_dispatch: plan, then apply with the plan id)."

prs=$(gh_api GET "/repos/$repo/commits/$sha/pulls") || die "can't list the pull requests of $sha"
pr=$(jq -c --arg s "$sha" '[.[] | select(.merged_at != null and .merge_commit_sha == $s)]' <<<"$prs")
case $(jq length <<<"$pr") in
  1) ;;
  0) die "$sha is not the merge of a pull request: only reviewed pull requests are applied. $manual" ;;
  *) die "$sha is the merge of more than one pull request. $manual" ;;
esac
n=$(jq -r '.[0].number' <<<"$pr") head=$(jq -r '.[0].head.sha' <<<"$pr") author=$(jq -r '.[0].user.login' <<<"$pr")
echo "pull request #$n by $author, last commit ${head:0:12}"

# Each reviewer's latest decision counts (a later "changes requested" or a dismissal cancels an approval), from people
# with write access; the approval must be of the last commit, the one whose plan was shown.
reviews=$(gh_list "/repos/$repo/pulls/$n/reviews") || die "can't read the reviews of #$n"
decisions=$(jq -c --arg a "$author" '[.[] | select(.user.login != $a and (.state | IN("APPROVED", "CHANGES_REQUESTED", "DISMISSED")))]
  | group_by(.user.login) | map(max_by(.submitted_at))' <<<"$reviews")
blocked=$(jq -r '[.[] | select(.state == "CHANGES_REQUESTED") | .user.login] | join(", ")' <<<"$decisions")
[[ -z $blocked ]] || die "#$n: changes requested by $blocked. $manual"
approvers=$(jq -r --arg h "$head" '[.[] | select(.state == "APPROVED" and .commit_id == $h
  and (.author_association | IN("OWNER", "MEMBER", "COLLABORATOR"))) | .user.login] | join(", ")' <<<"$decisions")
[[ -n $approvers ]] || die "#$n has no approval of its last commit (${head:0:12}) by someone other than $author. $manual"
echo "approved by $approvers"

comments=$(gh_list "/repos/$repo/issues/$n/comments") || die "can't read the comments of #$n"
marker=$(plan_marker "$TARGET")
line=$(jq -r --arg m "$marker" --arg b "$COMMENT_BOT" \
  '[.[] | select(.user.login == $b and (.body | startswith($m)))] | sort_by(.updated_at) | last | (.body // "") | split("\n") | .[0] // ""' \
  <<<"$comments")
[[ -n $line ]] || die "#$n has no plan of $TARGET (was it planned?). $manual"
planned='' id=''
if [[ $line =~ sha=([0-9a-f]{40}) ]]; then planned=${BASH_REMATCH[1]}; fi
[[ $planned == "$head" ]] || die "the plan of $TARGET in #$n is of commit ${planned:0:12}, not of its last commit ${head:0:12}. $manual"
if [[ $line =~ plan-id=([^ ]*) ]]; then id=${BASH_REMATCH[1]}; fi
valid_plan_id "$id" || die "the last plan of $TARGET in #$n failed, so there is no reviewed plan. $manual"
echo "reviewed plan of $TARGET: $id"
{ echo "plan-id=$id"; echo "pr-number=$n"; } >>"${GITHUB_OUTPUT:?}"
