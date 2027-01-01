#!/usr/bin/env bash
# shellcheck disable=SC2016 # backquotes in dotnet's own messages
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
check go $'{"Action":"run","Package":"x","Test":"TestA"}\n{"Action":"output","Package":"x","Test":"TestA","Output":"--- PASS: TestA (0.00s)\\n"}\n{"Action":"pass","Package":"x","Test":"TestA","Elapsed":0}\n{"Action":"skip","Package":"x","Test":"TestB"}\n{"Action":"pass","Package":"x","Elapsed":0.1}' \
  "unit tests: 1 passed, 0 failed, 1 skipped; $none"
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
# A bundle per target: each has its own total. Swift Testing counts apart, and XCTest says 0 then.
check ios $'Test Suite \'All tests\' passed at 10:00.\n\t Executed 5 tests, with 2 tests skipped and 1 failure (0 unexpected) in 0.1 (0.2) seconds\nTest Suite \'All tests\' passed at 10:01.\n\t Executed 0 tests, with 0 failures (0 unexpected) in 0.0 (0.0) seconds' \
  "unit tests: 2 passed, 1 failed, 2 skipped; $none"
check ios $'Test Suite \'All tests\' passed at 10:00.\n\t Executed 0 tests, with 0 failures (0 unexpected) in 0.0 (0.0) seconds\n◇ Test run started.\n✔ Test add() passed after 0.001 seconds.\n✘ Test sub() failed after 0.001 seconds with 1 issue.\n➜ Test later() skipped.\n✘ Test run with 3 tests in 1 suite failed after 0.002 seconds with 1 issue.' \
  "unit tests: 1 passed, 1 failed, 1 skipped; $none"
# XCTest's own lines about a skipped test are in its totals already.
xc=$'Test Case \'-[AppTests.A testA]\' skipped (0.001 seconds).\nTest Case \'-[AppTests.A testB]\' passed (0.001 seconds).\nTest Suite \'All tests\' passed at 10:00.\n\t'
check ios "$xc Executed 5 tests, with 1 test skipped and 0 failures (0 unexpected) in 0.1 (0.2) seconds" "unit tests: 4 passed, 0 failed, 1 skipped; $none"
check node $'> a@1.0.0 test\nTests:       2 passed, 2 total\n> b@1.0.0 test\nTests:       1 skipped, 3 passed, 4 total' "unit tests: 5 passed, 0 failed, 1 skipped; $none"
check node 'no summary here' ''
# No test ran: a warning, on top of the summary if there is one.
empty() { # language, log, yes|no
  (source lib/common.sh && mark_start "$t/log.start") && printf '%s\n' "$2" >"$t/log"
  got=$(LANGUAGE=$1 TEST_LOG=$t/log WORKING_DIRECTORY=$t/w RUNNER_TEMP=$t COUNT_ONLY=true lib/test-summary.sh)
  if [[ $3 == yes && $got == '::warning::'*'checked nothing'* && $(wc -l <<<"$got") -eq 1 ]] || [[ $3 == no && -z $got ]]; then :
  else echo "✗ $1, no tests ($3): got '$got' for: $2"; fails=$((fails + 1)); fi
}
empty terraform 'Success! 0 passed, 0 failed.' yes
empty terraform 'Success! 2 passed, 0 failed.' no
empty ruby $'All examples were filtered out\n\n0 examples, 0 failures' yes
empty ruby '3 examples, 0 failures, 3 pending' yes
empty ruby '3 examples, 0 failures' no
empty rust 'test result: ok. 0 passed; 0 failed; 0 ignored; 0 measured; 4 filtered out' yes
empty dotnet 'No test matches the given testcase filter `Category=Integration` in /w/bin/A.Tests.dll' yes
empty dotnet $'No test matches the given testcase filter `Category=Integration` in /w/bin/A.Tests.dll\nPassed!  - Failed:     0, Passed:     2, Skipped:     0, Total:     2' no
empty go $'?   \texample.com/a\t[no test files]\nok  \texample.com/b\t0.004s [no tests to run]' yes
empty go $'?   \texample.com/a\t[no test files]\nok  \texample.com/b\t0.004s' no
empty node $'ℹ tests 0\nℹ pass 0\nℹ fail 0' yes
empty node 'a command of the team: all good' no
empty node $'Tests:       4 passed, 4 total\nTests:       0 total' no
empty node $'Tests:       2 skipped, 2 total\nTests:       0 total' yes
empty go '{"Action":"pass","Package":"x","Test":"TestA"}' no
empty ios $'Executed 0 tests, with 0 failures (0 unexpected) in 0.0 (0.0) seconds\n✔ Test run with 2 tests in 1 suite passed after 0.001 seconds.' no
empty ios $'Test Case \'-[A t]\' skipped (0.001 seconds).\nExecuted 2 tests, with 1 test skipped and 0 failures (0 unexpected) in 0.0 (0.0) seconds' no
empty android $'> Task :app:processDebugUnitTestJavaRes NO-SOURCE\n> Task :app:testDebugUnitTest NO-SOURCE\nBUILD SUCCESSFUL in 3s' yes
empty android $'> Task :app:testDebugUnitTest FROM-CACHE\n> Task :lib:testDebugUnitTest NO-SOURCE\nBUILD SUCCESSFUL in 3s' no
empty ios 'Executed 0 tests, with 0 failures (0 unexpected) in 0.0 (0.0) seconds' yes
# lib/run.sh keeps the command's status and output, and warns only about a run that passed.
runs() { (cd "$t" && env RUNNER_TEMP="$t" COUNT_TESTS=terraform WORKING_DIRECTORY=w COMMAND="$1" "$BASH" "$OLDPWD/lib/run.sh" 2>&1); }
if got=$(runs 'echo "Success! 0 passed, 0 failed."') && [[ $got == *'Success! 0 passed'*'::warning::'* ]]; then :; else echo "✗ run.sh, no tests: $got"; fails=$((fails + 1)); fi
if got=$(runs 'echo "0 passed, 0 failed."; exit 3'); then echo "✗ run.sh hid a failure"; fails=$((fails + 1))
elif rc=$?; [[ $rc != 3 || $got == *warning* ]]; then echo "✗ run.sh: exit $rc: $got"; fails=$((fails + 1)); fi
# A process the command leaves in the background keeps the output open: the step ends with the command all the same, with
# the whole output and its status. (To a file: a $(...) would wait for that process itself.)
for want in 0 3; do
  s=$(date +%s) rc=0
  (cd "$t" && env RUNNER_TEMP="$t" COUNT_TESTS=terraform WORKING_DIRECTORY=w COMMAND="sleep 30 & echo \$! >$t/pid; seq 1 20000; echo 'Success! 2 passed, 0 failed.'; exit $want" \
    "$BASH" "$OLDPWD/lib/run.sh" >"$t/bg.log" 2>&1) || rc=$?
  took=$(($(date +%s) - s))
  if ! kill -0 "$(cat "$t/pid")" 2>/dev/null; then echo "✗ run.sh, background process: it was stopped"; fails=$((fails + 1)); fi
  if [[ $rc != "$want" || $took -gt 15 || $(tail -1 "$t/bg.log") != 'Success! 2 passed, 0 failed.' || $(wc -l <"$t/bg.log") -ne 20002 ]]; then
    echo "✗ run.sh, background process: exit $rc (want $want) after $took s, $(wc -l <"$t/bg.log") lines, the last: $(tail -1 "$t/bg.log")"; fails=$((fails + 1)); fi
  kill "$(cat "$t/pid")" 2>/dev/null || true
done
# A log that can't be written fails the step, whatever the command says.
if (source lib/common.sh && TEST_LOG=$t/log && rm -f "$TEST_LOG" && mkdir "$TEST_LOG" && run_logged true) >/dev/null 2>&1; then echo "✗ run_logged passed without its log"; fails=$((fails + 1)); fi
if ls "$t"/ci-steps-tests.* >/dev/null 2>&1; then echo "✗ run.sh left its log"; fails=$((fails + 1)); fi
[[ $fails == 0 ]] && echo "test-summary: ok"
exit "$fails"
