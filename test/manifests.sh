#!/usr/bin/env bash
# deploy/manifests refuse-older, against a local manifests repository: an older run that finishes late (or is run
# again) can't undo a newer deploy, whether the newer one landed before it started or while it was pushing. Needs yq.
set -euo pipefail
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
fails=0
pass() { echo "ok: $*"; }
fail() { echo "FAIL: $*"; fails=$((fails + 1)); }
overlay=apps/api/overlays/dev values=apps/chart/values-dev.yaml
m=$work/m.git
git init -q --bare -b main "$m"
mkdir -p "$work/w" "$work/rt" && cp -R "$root/test/fixtures/manifests/apps" "$work/w/"
c() { git -C "$work/w" -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false "$@"; }
c init -q -b main && c add -A && c commit -qm init && c push -q "$m" main

deploy() {  # OVERLAY NAME TAG [VAR=value...]
  local o=$1 n=$2 t=$3; shift 3
  env RUNNER_TEMP="$work/rt" GITHUB_OUTPUT="$work/out" GITHUB_STEP_SUMMARY="$work/summary" REPOSITORY=o/m URL="$m" SERVER='' API='' TOKEN='' REF=main \
    OVERLAY="$o" NAME="$n" NEW_NAME=registry.example/api TAG="$t" DIGEST="sha256:$(printf '%064d' 1)" MODE=push MESSAGE='' REFUSE_OLDER=true "$@" \
    "$BASH" "$root/deploy/manifests/manifests.sh" >"$work/log" 2>&1
}
now() { git -C "$m" show "main:$overlay/kustomization.yaml" | yq '.images[] | select(.name == "api") | .newTag'; }
runs() {  # NAME TAG
  if [[ $(now) == "$2" ]]; then pass "$1"; else fail "$1: the overlay runs $(now), not $2; $(tail -2 "$work/log")"; fi
}
refused() { if deploy "${@:2}"; then fail "$1: deployed"; elif grep -q 'nothing was changed' "$work/log"; then pass "$1"; else fail "$1: $(tail -3 "$work/log")"; fi; }

deploy "$overlay" api 1.4.1-9 || fail "first deploy: $(cat "$work/log")"
deploy "$overlay" api 1.4.1-10 || fail "newer deploy: $(cat "$work/log")"; runs "a newer version replaces an older one (10 after 9)" 1.4.1-10
refused "an older run is refused" "$overlay" api 1.4.1-9; runs "and the newer version stays" 1.4.1-10
if deploy "$overlay" api 1.4.1-10 && grep -q 'nothing to do' "$work/log"; then pass "the same version again: nothing to do"; else fail "same version: $(tail -2 "$work/log")"; fi
if deploy "$overlay" api 1.4.1-9 REFUSE_OLDER=false; then runs "without refuse-older it rolls back" 1.4.1-9; else fail "roll back: $(tail -2 "$work/log")"; fi

# The race: the slower run cloned before the newer one pushed. git push of 1.4.2 is held back until 1.4.3 has landed.
real=$(command -v git); mkdir "$work/bin"
cat >"$work/bin/git" <<FAKE
#!/bin/sh
if [ "\$1" = push ] && [ ! -e "$work/raced" ]; then
  : >"$work/raced"
  env PATH="$PATH" "$BASH" "$work/newer.sh"
fi
exec "$real" "\$@"
FAKE
chmod +x "$work/bin/git"
# shellcheck disable=SC2016 # expanded by newer.sh
{ declare -f deploy; declare -p work m root overlay; echo 'deploy "$overlay" api 1.4.3 GITHUB_OUTPUT="$work/out2"; cp "$work/log" "$work/log2"'; } >"$work/newer.sh"
refused "a newer deploy that lands while an older one is pushing wins" "$overlay" api 1.4.2 PATH="$work/bin:$PATH"
[[ -e $work/raced ]] || fail "the race didn't happen"
runs "and stays" 1.4.3

git -C "$work/w" pull -q "$m" main && yq -i '(.images[] | select(.name == "api") | .newTag) = "latest"' "$work/w/$overlay/kustomization.yaml"
c commit -qam latest && c push -q "$m" main
if deploy "$overlay" api 1.0.0; then runs "a tag that isn't a version is replaced" 1.0.0; else fail "over latest: $(tail -2 "$work/log")"; fi
if deploy "$overlay" new-image 1.0.0 && grep -q '^::warning::kustomization.yaml had no images entry for new-image' "$work/log" && deploy "$overlay" new-image 1.0.1 && ! grep -q '^::warning' "$work/log"; then
  pass "an image the overlay doesn't have yet: added, with a warning"; else fail "new image: $(tail -2 "$work/log")"; fi

# Pull requests: two images with the same tag in one overlay are two pull requests. The fake API answers with the branch.
# shellcheck disable=SC2016 # the fake's own variables
printf '#!/bin/sh\nwhile [ "$1" != -d ]; do shift; done\nprintf %%s "$2" | jq "{html_url: .head}"\n' >"$work/bin/curl" && chmod +x "$work/bin/curl"
rm "$work/bin/git"
images() { git -C "$m" show "$1:$overlay/kustomization.yaml" | yq '[.images[] | .name + "=" + .newTag] | join(" ")'; }
for n in api registry.example:5000/acme/worker; do
  deploy "$overlay" "$n" 7.0.0 MODE=pr API=http://127.0.0.1:9 PATH="$work/bin:$PATH" || fail "pull request for $n: $(tail -3 "$work/log")"
  sed -n 's/^pull-request-url=//p' "$work/out" | tail -1 >>"$work/prs"
done
if [[ $(sort -u "$work/prs" | wc -l) -eq 2 && $(images "$(head -1 "$work/prs")") == *api=7.0.0* && $(images "$(tail -1 "$work/prs")") == *acme/worker=7.0.0* ]]; then
  pass "a pull request per image, also with the same tag"; else fail "pull requests: $(tr '\n' ' ' <"$work/prs")"; fi

helm() { git -C "$m" show "main:$values" | yq .image.tag; }
deploy "$values" image 2.0.1 || fail "helm: $(cat "$work/log")"
if [[ $(helm) == 2.0.1@sha256:* ]]; then pass "a values file whose tag holds the digest"; else fail "helm tag: $(helm)"; fi
refused "an older version in a values file is refused" "$values" image 2.0.0
if deploy "$values" image 2.0.2 && [[ $(helm) == 2.0.2@* ]]; then pass "a newer one is deployed"; else fail "helm newer: $(helm) $(tail -2 "$work/log")"; fi

if deploy "$values" api.image 2.0.3 && grep -q '^::warning::.* had no api.image' "$work/log"; then pass "a key the values file doesn't have: a warning"; else fail "helm key: $(tail -2 "$work/log")"; fi

if (( fails )); then echo "$fails check(s) failed"; exit 1; fi
echo "all manifests checks passed"
