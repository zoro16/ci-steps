#!/usr/bin/env bash
# release/github on GitHub, against a fake gh: a new release, a re-run on the same commit, and a version that another
# commit has already (as a release, a tag or a draft). test/forgejo.sh does the same through Forgejo's API.
set -euo pipefail
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
fails=0
pass() { echo "ok: $*"; }
fail() { echo "FAIL: $*"; fails=$((fails + 1)); }
A=0123456789abcdef0123456789abcdef01234567 B=89abcdef0123456789abcdef0123456789abcdef T=feedfacefeedfacefeedfacefeedfacefeedface

# The fake GitHub: RELEASE is the existing release's target, TAG the commit the tag is of ("annotated COMMIT": through a
# tag object), DOWN makes the API fail. Branch "trunk" is at $A.
mkdir "$work/bin"
cat >"$work/bin/gh" <<'FAKE'
#!/usr/bin/env bash
echo "$*" >>"$CALLS"
[[ $1 != api || -z ${DOWN:-} ]] || { echo 'gh: Bad Gateway (HTTP 502)' >&2; exit 1; }
none() { echo '{"message":"Not Found"}'; echo 'gh: Not Found (HTTP 404)' >&2; exit 1; }
case "$1 $2" in
  "release view") [[ -n ${RELEASE:-} ]] || { echo 'release not found' >&2; exit 1; }; echo "https://example.test/existing ${IS_DRAFT:-false} $RELEASE" ;;
  "release create") [[ -z ${FORBID:-} ]] || { echo 'HTTP 403: Resource not accessible by integration' >&2; exit 1; }
    echo "https://example.test/releases/$3" ;;
  "api repos/org/app/git/ref/tags/"*) case ${TAG:-} in '') none ;; annotated*) echo "tag $TAG_OBJECT" ;; *) echo "commit $TAG" ;; esac ;;
  "api repos/org/app/git/tags/$TAG_OBJECT") echo "${TAG#annotated }" ;;
  "api repos/org/app/commits/trunk") echo "$TRUNK" ;;
  "api "*) none ;;
esac
FAKE
chmod +x "$work/bin/gh"
# rel [VAR=value...]: release 1.0.0 at commit A.
rel() {
  : >"$work/calls"; : >"$work/out"
  env PATH="$work/bin:$PATH" CALLS="$work/calls" TAG_OBJECT=$T TRUNK=$A GITHUB_OUTPUT="$work/out" GITHUB_STEP_SUMMARY="$work/summary" GH_REPO=org/app \
    VERSION=1.0.0 PREFIX=v TARGET=$A DRAFT=false PRERELEASE=auto DRY_RUN=false "$@" "$BASH" "$root/release/github/release.sh" >"$work/log" 2>&1
}
created() { grep -q '^release create' "$work/calls"; }
url() { sed -n 's/^url=//p' "$work/out"; }
why() { tail -3 "$work/log" "$work/calls"; }
made() { local n=$1; shift; if rel "$@" && created && [[ $(url) == https://example.test/releases/* ]]; then pass "$n"; else fail "$n: $(why)"; fi; }
skips() { local n=$1; shift; if rel "$@" && ! created && [[ $(url) == https://example.test/existing ]]; then pass "$n"; else fail "$n: $(why)"; fi; }
no() { local n=$1 want=$2; shift 2; if rel "$@"; then fail "$n: passed"; elif created; then fail "$n: made a release"; elif grep -qE -- "$want" "$work/log"; then pass "$n"; else fail "$n: $(why)"; fi; }

made "a new version: tag and release"
grep -q "^release create v1.0.0 --target $A --title v1.0.0 --generate-notes$" "$work/calls" || fail "create arguments: $(cat "$work/calls")"
made "a pre-release" VERSION=1.0.0-rc.1
grep -q -- '--prerelease' "$work/calls" || fail "pre-release arguments: $(cat "$work/calls")"
made "a tag pushed by hand on this commit gets its release" TAG=$A
made "an annotated one too" "TAG=annotated $A"
skips "a re-run on the same commit" RELEASE=main TAG=$A
skips "a re-run, annotated tag" RELEASE=main "TAG=annotated $A"
skips "a target that is the tag object itself" RELEASE=main "TAG=annotated $A" TARGET=$T
skips "a branch as target, at the released commit" RELEASE=trunk TAG=$A TARGET=trunk
skips "a draft of this commit, asked for" RELEASE=$A IS_DRAFT=true DRAFT=true FILES=x
skips "a draft made by hand on a branch: nothing to compare" RELEASE=main IS_DRAFT=true
if grep -q "^::warning::release v1.0.0 is a draft, so it isn't published" "$work/log"; then pass "... and says that it isn't published"; else fail "draft: $(why)"; fi
no "a draft that a killed run left while it uploaded the files" 'is a draft: an earlier run stopped' RELEASE=$A IS_DRAFT=true FILES=app.zip
no "another commit's release" "tag v1.0.0 is of commit 89abcdef0123, not of this run's 0123456789ab: this commit was not released" RELEASE=main TAG=$B
no "another commit's release, annotated tag" 'is of commit 89abcdef0123' RELEASE=main "TAG=annotated $B"
no "another commit's tag, no release yet" 'is of commit 89abcdef0123' TAG=$B
no "another commit's draft" 'draft release v1.0.0 is of commit 89abcdef0123' RELEASE=$B IS_DRAFT=true
no "a target that isn't in the repository" "'nope' is not a commit or branch" RELEASE=main TAG=$A TARGET=nope
no "GitHub's API down: not taken for a missing tag" 'could not look up' DOWN=1
skips "a monorepo's project, unchanged since: a warning" RELEASE=main TAG=$B PREFIX=api/v
grep -q '::warning::tag api/v1.0.0 is of commit 89abcdef0123' "$work/log" || fail "monorepo: no warning: $(why)"
if rel DRY_RUN=true DOWN=1 && [[ ! -s $work/calls ]]; then pass "a dry run asks GitHub nothing"; else fail "dry run: $(why)"; fi
refuses() { local n=$1 want=$2; shift 2; if rel "$@"; then fail "$n: passed"; elif grep -qE -- "$want" "$work/log"; then pass "$n"; else fail "$n: $(why)"; fi; }
refuses "the job token may not tag a commit with other workflow files: what to do" "push the tag yourself \\(git tag v1.0.0 $A" FORBID=1
refuses "with the tag there, a 403 is something else" 'could not create release v1.0.0' FORBID=1 TAG=$A

if (( fails > 0 )); then echo "$fails release/github check(s) failed"; exit 1; fi
echo "all release/github checks passed"
