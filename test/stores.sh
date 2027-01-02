#!/usr/bin/env bash
# Store release actions against test/fixtures/stores/stub.py: Google Play (upload, re-run, promote, dry run), App
# Store Connect (upload in parts, TestFlight group, re-run, submit for review) and AppGallery (upload, wait, submit
# with retry), plus the failures each must report. Needs python3, openssl, curl, jq. Run from anywhere.
set -euo pipefail
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
work=$(mktemp -d)
port=$(python3 -I -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')
stub=http://127.0.0.1:$port
export RUNNER_TEMP=$work/runner GITHUB_OUTPUT=$work/output GITHUB_STEP_SUMMARY=$work/summary CI_STEPS_POLL_SECONDS=0
mkdir -p "$RUNNER_TEMP"
fails=0
pass() { echo "ok: $*"; }
fail() { echo "FAIL: $*"; fails=$((fails + 1)); }
out() { sed -n "s/^$1=//p" "$GITHUB_OUTPUT" | tail -1; }
state() { curl -fsS "$stub/_state" | jq -r "$1"; }
calls() { jq -sr "$1" "$work/stub.log"; }
# expect_fail TEXT NAME CMD...: CMD must fail, and its output contain TEXT.
expect_fail() {
  local text=$1 name=$2; shift 2
  if "$@" >"$work/neg.log" 2>&1; then fail "$name: succeeded"
  elif grep -qF -- "$text" "$work/neg.log"; then pass "$name"
  else fail "$name: no '$text' in: $(tail -3 "$work/neg.log")"; fi
}

# --- keys and files
openssl genrsa -out "$work/sa.pem" 2048 2>/dev/null && openssl pkey -in "$work/sa.pem" -pubout -out "$work/sa.pub"
openssl genrsa -out "$work/other.pem" 2048 2>/dev/null
openssl ecparam -name prime256v1 -genkey -noout 2>/dev/null | openssl pkcs8 -topk8 -nocrypt -out "$work/asc.p8"
openssl pkey -in "$work/asc.p8" -pubout -out "$work/asc.pub"
sa_json() { jq -n --rawfile k "$1" --arg t "$stub/token" '{type: "service_account", client_email: "ci@p.iam.gserviceaccount.com", private_key: $k, token_uri: $t}'; }
head -c 300001 /dev/urandom >"$work/app.aab"
head -c 200003 /dev/urandom >"$work/app.ipa"
head -c 1000 /dev/urandom >"$work/mapping.txt"

STUB_LOG=$work/stub.log STUB_SA_PUBKEY=$work/sa.pub STUB_ASC_PUBKEY=$work/asc.pub STUB_ASC_KID=ABC123DEFG \
  python3 -I "$root/test/fixtures/stores/stub.py" "$port" >"$work/stub.out" 2>&1 &
pid=$!
# shellcheck disable=SC2154 # rc is assigned inside the trap
trap 'rc=$?; kill $pid 2>/dev/null; wait $pid 2>/dev/null || true; rm -rf "$work"; exit $rc' EXIT
for _ in $(seq 1 50); do curl -fsS "$stub/_state" >/dev/null 2>&1 && break; sleep 0.1; done

# ================================================================ Google Play
play() { env PACKAGE_NAME=dev.cisteps.fixture API_URL="$stub" SERVICE_ACCOUNT_JSON="$(sa_json "$work/sa.pem")" "$@" "$root/release/google-play/play.sh"; }
: >"$GITHUB_OUTPUT"
if play FILE="$work/app.aab" MAPPING_FILE="$work/mapping.txt" TRACK=internal >"$work/p1.log" 2>&1 && [[ $(out version-code) == 103 ]] \
  && [[ $(state '.play_tracks.internal.releases[0].versionCodes[0]') == 103 ]]; then pass "play: upload to internal"
else fail "play: upload to internal: $(tail -3 "$work/p1.log")"; fi
if [[ $(calls '[.[] | select(.path | endswith("deobfuscationFiles/proguard"))] | length') == 1 ]]; then pass "play: mapping uploaded"; else fail "play: mapping not uploaded"; fi
: >"$GITHUB_OUTPUT"
if play FILE="$work/app.aab" >"$work/p2.log" 2>&1 && [[ $(out version-code) == 103 ]] && grep -q 'already has this file' "$work/p2.log"; then
  pass "play: a re-run finds the uploaded file"; else fail "play: re-run: $(tail -3 "$work/p2.log")"; fi
head -c 300001 /dev/urandom >"$work/other.aab"
expect_fail 'a different file with this versionCode' "play: another file with a used versionCode" play FILE="$work/other.aab"
: >"$GITHUB_OUTPUT"
if play VERSION_CODE=103 TRACK=production STATUS=inProgress USER_FRACTION=0.2 RELEASE_NOTES='Bug fixes' >"$work/p3.log" 2>&1 \
  && [[ $(state '.play_tracks.production.releases[0] | "\(.versionCodes[0]) \(.status) \(.userFraction) \(.releaseNotes[0].text)"') == "103 inProgress 0.2 Bug fixes" ]]; then
  pass "play: promote 103 to production, staged"; else fail "play: promote: $(tail -3 "$work/p3.log")"; fi
before=$(calls '[.[] | select(.path | endswith(":commit"))] | length')
if play VERSION_CODE=103 TRACK=beta DRY_RUN=true >"$work/p4.log" 2>&1 && [[ $(calls '[.[] | select(.path | endswith(":commit"))] | length') == "$before" ]] \
  && [[ $(state '.play_tracks.beta') == null ]]; then pass "play: dry run validates, commits nothing"; else fail "play: dry run: $(tail -3 "$work/p4.log")"; fi
expect_fail 'Invalid JWT Signature' "play: a wrong service account key" env SERVICE_ACCOUNT_JSON="$(sa_json "$work/other.pem")" PACKAGE_NAME=dev.cisteps.fixture API_URL="$stub" FILE="$work/app.aab" "$root/release/google-play/play.sh"
expect_fail 'needs user-fraction' "play: inProgress without user-fraction" play VERSION_CODE=103 STATUS=inProgress
expect_fail 'could not be found' "play: a versionCode Play doesn't have" play VERSION_CODE=999 TRACK=production
expect_fail 'Package not found' "play: an unknown package" env PACKAGE_NAME=com.example.other API_URL="$stub" SERVICE_ACCOUNT_JSON="$(sa_json "$work/sa.pem")" VERSION_CODE=1 "$root/release/google-play/play.sh"

# ================================================================ App Store Connect
asc() { env BUNDLE_ID=dev.cisteps.fixture VERSION=1.4.0 BUILD_NUMBER=103 KEY_ID=ABC123DEFG ISSUER_ID=69a6de70-0000-47e3-e053-5b8c7c11a4d1 \
  PRIVATE_KEY="$(cat "$work/asc.p8")" API_URL="$stub" TIMEOUT=20 "$@" "$root/release/app-store/app-store.sh"; }
: >"$GITHUB_OUTPUT"
if asc MODE=upload FILE="$work/app.ipa" TESTFLIGHT_GROUPS=' Internal QA ,' ENCRYPTION=false >"$work/a1.log" 2>&1 && [[ $(out build-id) == b103 ]] \
  && [[ $(state '.asc_group_builds[0] | join(" ")') == "g1 b103" ]] && [[ $(state '.asc_builds.b103.encryption') == false ]] \
  && [[ $(calls '[.[] | select(.path | startswith("/asc-upload/"))] | length') == 2 ]]; then pass "app store: upload in 2 parts, TestFlight group, export compliance"
else fail "app store: upload: $(tail -3 "$work/a1.log")"; fi
if ! grep -q 'Beta App Review' "$work/a1.log" && asc MODE=upload FILE="$work/app.ipa" TESTFLIGHT_GROUPS=Partners >"$work/a1b.log" 2>&1 && grep -q '^::warning::TestFlight group Partners has external testers' "$work/a1b.log"; then
  pass "app store: an external TestFlight group waits for Beta App Review"; else fail "app store: external group: $(tail -3 "$work/a1b.log")"; fi
if asc MODE=upload FILE="$work/app.ipa" >"$work/a2.log" 2>&1 && grep -q '^::warning::App Store Connect already has' "$work/a2.log" && grep -q 'nothing was uploaded' <<<"$(tail -1 "$GITHUB_STEP_SUMMARY")" && [[ $(state '.asc_uploads | length') == 1 ]]; then
  pass "app store: a re-run doesn't upload again"; else fail "app store: re-run: $(tail -3 "$work/a2.log")"; fi
if asc MODE=submit RELEASE_TYPE=MANUAL >"$work/a3.log" 2>&1 && [[ $(state '.asc_versions.v1 | "\(.state) \(.build) \(.releaseType)"') == "WAITING_FOR_REVIEW b103 MANUAL" ]]; then
  pass "app store: submit 1.4.0 (103) for review"; else fail "app store: submit: $(tail -3 "$work/a3.log")"; fi
# Run again after it was submitted, and after it was released: done. Another build or version can't go in meanwhile.
versions() { curl -fsS -X POST -d "{\"asc_versions\": $1}" "$stub/_state"; }
if asc MODE=submit >"$work/a3b.log" 2>&1 && grep -q '^::notice::.*build 103 is WAITING_FOR_REVIEW already' "$work/a3b.log" && versions '{"v1": {"version": "1.4.0", "state": "READY_FOR_DISTRIBUTION", "build": "b103"}}' \
  && asc MODE=submit >"$work/a3b.log" 2>&1 && grep -q 'is READY_FOR_DISTRIBUTION already' "$work/a3b.log"; then pass "app store: a submission that is run again"; else fail "app store: run again: $(tail -3 "$work/a3b.log")"; fi
versions '{"v1": {"version": "1.4.0", "state": "READY_FOR_DISTRIBUTION", "build": "b99"}}'
expect_fail 'already READY_FOR_DISTRIBUTION: release a new version number' "app store: the version is out with another build" asc MODE=submit
versions '{"v1": {"version": "1.4.0", "state": "PREPARE_FOR_SUBMISSION"}}'
expect_fail 'already WAITING_FOR_REVIEW' "app store: a second submission while one is in review" asc MODE=submit
# An open submission holds something else (an in-app event) and Apple refuses the version with a 409: nothing may be
# submitted. Once it takes the version, both go; a version an earlier run added isn't added again.
submission() { curl -fsS -X POST -d "$(jq -n --argjson items "$1" --argjson refuse "$2" '{asc_submissions: {s1: {state: "READY_FOR_REVIEW", items: $items}}, asc_refuse_item: $refuse}')" "$stub/_state"; }
submitted() { state '.asc_submissions.s1 | "\(.state) \(.items | join(","))"'; }
submission '["event1"]' true
expect_fail 'cannot be reviewed' "app store: a version Apple refuses isn't taken for one already added" asc MODE=submit
if [[ $(submitted) == "READY_FOR_REVIEW event1" ]]; then pass "app store: ... and what waited there wasn't submitted"; else fail "app store: submitted without the version: $(submitted)"; fi
submission '["event1"]' false
if asc MODE=submit >"$work/a4.log" 2>&1 && [[ $(submitted) == "WAITING_FOR_REVIEW event1,v1" ]]; then pass "app store: added to an open submission"; else fail "app store: open submission: $(submitted) $(tail -3 "$work/a4.log")"; fi
submission '["v1"]' false
versions '{"v1": {"version": "1.4.0", "state": "PREPARE_FOR_SUBMISSION"}}'
if asc MODE=submit >"$work/a5.log" 2>&1 && grep -q 'already in the submission' "$work/a5.log" && [[ $(submitted) == "WAITING_FOR_REVIEW v1" ]]; then
  pass "app store: added by an earlier run"; else fail "app store: earlier run: $(submitted) $(tail -3 "$work/a5.log")"; fi
# One version is open at a time: a new app's 1.0, or a rejected one. Apple takes no second, so it gets this number.
for s in PREPARE_FOR_SUBMISSION REJECTED; do
  curl -fsS -X POST -d "{\"asc_versions\": {\"v0\": {\"version\": \"1.3.0\", \"state\": \"READY_FOR_DISTRIBUTION\"}, \"v1\": {\"version\": \"1.0\", \"state\": \"$s\"}}, \"asc_submissions\": {}}" "$stub/_state"
  if asc MODE=submit >"$work/a6.log" 2>&1 && grep -q '^::notice::App Store version 1.0 was open' "$work/a6.log" && [[ $(state '.asc_versions | "\(length) \(.v1.version) \(.v1.state) \(.v1.build) \(.v1.releaseType) \(.v0.version)"') == "2 1.4.0 WAITING_FOR_REVIEW b103 AFTER_APPROVAL 1.3.0" ]]; then
    pass "app store: the open version ($s) gets the number"; else fail "app store: open version: $(state '.asc_versions | tojson') $(tail -3 "$work/a6.log")"; fi
done
# What Apple leaves behind with a rejection: the submission stays, and only a person can send it again.
curl -fsS -X POST -d '{"asc_versions": {"v1": {"version": "1.3.1", "state": "REJECTED"}}, "asc_submissions": {"s1": {"state": "UNRESOLVED_ISSUES", "items": ["v1"]}}}' "$stub/_state"
expect_fail "press 'Resubmit to App Review'" "app store: a rejected submission: what a person has to do" asc MODE=submit
if [[ $(state '.asc_versions.v1 | "\(.version) \(.build)"') == '1.4.0 b103' ]]; then pass "app store: ... with the new version and build in place"; else fail "app store: rejected: $(state '.asc_versions | tojson')"; fi
curl -fsS -X POST -d '{"asc_versions": {"v0": {"version": "1.3.0", "state": "READY_FOR_DISTRIBUTION"}}, "asc_submissions": {}}' "$stub/_state"
if asc MODE=submit >"$work/a7.log" 2>&1 && grep -q '^created App Store version 1.4.0' "$work/a7.log"; then pass "app store: none is open: a new one"; else fail "app store: new version: $(tail -3 "$work/a7.log")"; fi
expect_fail 'has no build 1.4.0 (104)' "app store: submit a build that was never uploaded" asc MODE=submit BUILD_NUMBER=104
expect_fail 'HTTP 401' "app store: a key the API doesn't know" asc MODE=submit KEY_ID=WRONGKEY1
expect_fail 'rejected build 1.4.0 (66) before: INVALID' "app store: a re-run of a build Apple found invalid" asc MODE=upload BUILD_NUMBER=66 FILE="$work/app.ipa"
expect_fail 'version must be X.Y.Z' "app store: a pre-release version" asc MODE=upload VERSION=1.4.0-beta.1 FILE="$work/app.ipa"

# ================================================================ AppGallery
agc() { env CLIENT_ID=agc-id CLIENT_SECRET=agc-secret API_URL="$stub" TIMEOUT=20 "$@" "$root/release/appgallery/appgallery.sh"; }
: >"$GITHUB_OUTPUT"
if agc PACKAGE_NAME=dev.cisteps.fixture FILE="$work/app.aab" CHINESE_MAINLAND=false >"$work/h1.log" 2>&1 && [[ $(out app-id) == 104000001 ]] \
  && [[ -n $(out package-id) ]] && grep -q 'processed package' "$work/h1.log" && [[ $(state '.agc_submitted | length') == 0 ]] \
  && [[ $(calls '[.[] | select(.path == "/api/publish/v2/upload-url/for-obs")][0].query.chineseMainlandFlag') == 0 ]]; then
  pass "appgallery: upload to the draft, wait for processing"; else fail "appgallery: upload: $(tail -3 "$work/h1.log")"; fi
if agc APP_ID=104000001 FILE="$work/app.aab" SUBMIT=true REMARK='release 1.4.0' >"$work/h2.log" 2>&1 && grep -q 'retrying' "$work/h2.log" \
  && [[ $(state '.agc_submitted[0].remark') == 'release 1.4.0' ]]; then pass "appgallery: submit, retried while AppGallery checks the package"
else fail "appgallery: submit: $(tail -3 "$work/h2.log")"; fi
expect_fail 'client secret is wrong' "appgallery: a wrong client secret" agc CLIENT_SECRET=nope APP_ID=104000001 FILE="$work/app.aab"
expect_fail 'no AppGallery app with package name' "appgallery: an unknown package" agc PACKAGE_NAME=com.example.other FILE="$work/app.aab"

if (( fails > 0 )); then echo "$fails store check(s) failed"; cat "$work/stub.out"; exit 1; fi
echo "all store checks passed"
