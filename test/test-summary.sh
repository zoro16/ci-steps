#!/usr/bin/env bash
# lib/test-summary.sh against canned runner output and coverage reports: each case is LANGUAGE, log text, expected line.
set -euo pipefail
cd "$(dirname "$0")/.."
t=$(mktemp -d) && trap 'rm -rf "$t"' EXIT
fails=0
check() {  # language, log, expected, [coverage file name, its content]
  # lib/common.sh's mark, as run_logged makes it: a report written in the same second must count.
  rm -rf "$t/w" && mkdir -p "$t/w" && (source lib/common.sh && mark_start "$t/log.start") && printf '%s\n' "$2" >"$t/log"
  [[ -z ${4:-} ]] || { mkdir -p "$t/w/$(dirname "$4")" && printf '%s\n' "$5" >"$t/w/$4"; }
  got=$(LANGUAGE=$1 TEST_LOG=$t/log WORKING_DIRECTORY=$t/w RUNNER_TEMP=$t GITHUB_STEP_SUMMARY=/dev/null lib/test-summary.sh)
  [[ $got == "$3" ]] || { echo "✗ $1: got '$got', want '$3'"; fails=$((fails + 1)); }
}
none='line coverage not reported'
check go $'=== RUN   TestA\n--- PASS: TestA (0.00s)\n    --- PASS: TestA/sub (0.00s)\n--- FAIL: TestB (0.00s)\n--- SKIP: TestC (0.00s)' \
  "unit tests: 2 passed, 1 failed, 1 skipped; $none"
check rust $'test result: ok. 3 passed; 0 failed; 1 ignored; 0 measured\ntest result: FAILED. 2 passed; 1 failed; 0 ignored; 0 measured' \
  "unit tests: 5 passed, 1 failed, 1 skipped; $none"
check ruby '12 examples, 1 failure, 2 pending' "unit tests: 9 passed, 1 failed, 2 skipped; $none"
check ruby '5 runs, 9 assertions, 1 failures, 1 errors, 1 skips' "unit tests: 2 passed, 2 failed, 1 skipped; $none"
check dotnet 'Failed!  - Failed:     1, Passed:     4, Skipped:     1, Total:     6, Duration: 1 s - A.Tests.dll (net10.0)' \
  "unit tests: 4 passed, 1 failed, 1 skipped; $none"
check dotnet 'Test summary: total: 6, failed: 1, succeeded: 4, skipped: 1, duration: 1.2s' "unit tests: 4 passed, 1 failed, 1 skipped; $none"
check terraform $'\e[32mSuccess!\e[0m 3 passed, 0 failed.' "unit tests: 3 passed, 0 failed, 0 skipped; $none"
check node $'ℹ tests 4\nℹ pass 3\nℹ fail 0\nℹ skipped 1\nℹ todo 0' "unit tests: 3 passed, 0 failed, 1 skipped; $none"
check node 'Tests:       1 failed, 2 skipped, 7 passed, 10 total' 'unit tests: 7 passed, 1 failed, 2 skipped; line coverage 81.25%' \
  coverage/coverage-summary.json '{"total":{"lines":{"pct":81.25}}}'
check node '      Tests  4 passed | 1 skipped (5)' 'unit tests: 4 passed, 0 failed, 1 skipped; line coverage 75.0%' \
  coverage/lcov.info $'SF:a.js\nLF:6\nLH:4\nend_of_record\nSF:b.js\nLF:2\nLH:2\nend_of_record'
check ruby '1 runs, 1 assertions, 0 failures, 0 errors, 0 skips' 'unit tests: 1 passed, 0 failed, 0 skipped; line coverage 92.5%' \
  coverage/.last_run.json '{"result":{"line":92.5}}'
check dotnet 'Passed!  - Failed:     0, Passed:     1, Skipped:     0, Total:     1' 'unit tests: 1 passed, 0 failed, 0 skipped; line coverage 66.7%' \
  TestResults/0f1e/coverage.cobertura.xml '<coverage line-rate="0.6667" branch-rate="0.5" version="1.9">'
# Gradle's JUnit XML: testsuite attributes, summed over files; failures and errors both fail.
JUNIT_DIR=$t/w/results check android 'BUILD FAILED' "unit tests: 2 passed, 2 failed, 1 skipped; $none" \
  results/TEST-dev.cisteps.fixture.GreetingTest.xml '<?xml version="1.0" encoding="UTF-8"?>
<testsuite name="dev.cisteps.fixture.GreetingTest" tests="5" skipped="1" failures="1" errors="1" timestamp="2026-12-23T10:00:00">'
check ios $'Test Suite \'All tests\' started\nExecuted 5 tests, with 1 failure (0 unexpected) in 0.012 (0.020) seconds\nExecuted 7 tests, with 2 failures (0 unexpected) in 0.1 (0.2) seconds' \
  "unit tests: 5 passed, 2 failed, 0 skipped; $none"
check node 'no summary here' ''
[[ $fails == 0 ]] && echo "test-summary: ok"
exit "$fails"
