#!/usr/bin/env bash
# The reviewed plan of TARGET for the commit being applied (GITHUB_SHA, on the branch that applies): the pull request
# that was merged as this commit, approved on its last commit by someone with write access who neither opened it nor
# wrote or pushed any of its commits, and the plan id in the plan comment this bot wrote for that last commit. Anything
# missing: nothing is applied.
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
branch=$(jq -r '.[0].head.ref' <<<"$pr") from=$(jq -r '.[0].head.repo.full_name // empty' <<<"$pr")
echo "pull request #$n by $author, last commit ${head:0:12}"
base=$(jq -r '.[0].base.ref' <<<"$pr")
[[ -z ${GITHUB_REF:-} || refs/heads/$base == "$GITHUB_REF" ]] || die "#$n was merged into $base, not into ${GITHUB_REF#refs/heads/}. $manual"
[[ $from == "$repo" ]] || die "#$n comes from ${from:-a deleted fork}, not from a branch of $repo. $manual"

# Who the change is from: whoever opened the pull request, wrote one of its commits (git's author and committer, which
# anyone can set) or pushed one (GitHub's record, which they can't). None of them can approve it.
commits=$(gh_list "/repos/$repo/pulls/$n/commits") || die "can't read the commits of #$n"
# The newest 100 changes of the branch: this list has no page numbers.
pushes=$(gh_api GET "/repos/$repo/activity?per_page=100&ref=$(jq -rn --arg b "refs/heads/$branch" '$b | @uri')") \
  || die "can't read who pushed to $branch. $manual"
pushers=$(jq -c --argjson c "$(jq -c '[.[].sha]' <<<"$commits")" '[.[] | select(.after | IN($c[]))]' <<<"$pushes")
jq -e --arg h "$head" 'any(.after == $h and .actor.login != null)' <<<"$pushers" >/dev/null \
  || die "GitHub has no record of who pushed ${head:0:12}, the last commit of #$n. $manual"
theirs=$(jq -cn --arg a "$author" --argjson p "$(jq -c '[.[].actor.login]' <<<"$pushers")" \
  --argjson c "$(jq -c '[.[] | .author.login, .committer.login]' <<<"$commits")" '[$a] + $p + $c | map(select(. != null)) | unique')

# Each reviewer's latest decision counts (a later "changes requested" or a dismissal cancels an approval); the approval
# must be of the last commit, the one whose plan was shown.
reviews=$(gh_list "/repos/$repo/pulls/$n/reviews") || die "can't read the reviews of #$n"
decisions=$(jq -c --arg a "$author" '[.[] | select(.user.login != $a and (.state | IN("APPROVED", "CHANGES_REQUESTED", "DISMISSED")))]
  | group_by(.user.login) | map(max_by(.submitted_at))' <<<"$reviews")
blocked=$(jq -r '[.[] | select(.state == "CHANGES_REQUESTED") | .user.login] | join(", ")' <<<"$decisions")
[[ -z $blocked ]] || die "#$n: changes requested by $blocked. $manual"
approvers=''
while IFS= read -r u; do
  [[ -n $u ]] || continue
  if jq -e --arg u "$u" 'index($u) != null' <<<"$theirs" >/dev/null; then
    echo "the approval by $u doesn't count: they wrote or pushed a commit of #$n"; continue
  fi
  # Being a member of the organization says nothing about this repository: ask what they may do here.
  access=$(gh_api GET "/repos/$repo/collaborators/$(jq -rn --arg u "$u" '$u | @uri')/permission") || access='{}'
  case $(jq -r '.permission // "unknown"' <<<"$access") in
    admin|maintain|write) approvers+="${approvers:+, }$u" ;;
    *) echo "the approval by $u doesn't count: no write access to $repo ($(jq -r '.permission // "GitHub did not say"' <<<"$access"))" ;;
  esac
done <<<"$(jq -r --arg h "$head" '.[] | select(.state == "APPROVED" and .commit_id == $h) | .user.login' <<<"$decisions")"
[[ -n $approvers ]] || die "#$n has no approval of its last commit (${head:0:12}) by someone with write access who didn't work on it. $manual"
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
