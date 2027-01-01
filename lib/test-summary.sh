#!/usr/bin/env bash
# Unit-test summary for the job's summary page: counts parsed from the test runner's own summary lines in TEST_LOG
# (written by lib/run.sh), and line coverage from a report the run left behind (newer than TEST_LOG.start). LANGUAGE picks
# the parser. Best effort: it never fails the step, and writes nothing when it finds nothing.
# Coverage reports, first found: Go's profile from unit-test/go, Istanbul's coverage-summary.json, lcov.info,
# SimpleCov's .last_run.json, Cobertura XML (coverlet's coverage.cobertura.xml).
# It warns when the runner passed without passing a test (a filter that matches nothing, all of them skipped): most
# runners count that as success. COUNT_ONLY=true (integration tests, lib/run.sh) does only that.
set -uo pipefail
export LC_NUMERIC=C  # 75.0%, not 75٫0% on a runner with another locale
log=${TEST_LOG:-}
[[ -f $log && -f $log.start ]] || exit 0
start=$(realpath "$log.start")
cd "${WORKING_DIRECTORY:-.}" || exit 0
clean=$(sed $'s/\033\\[[0-9;]*m//g' "$log")  # no colour codes (BusyBox sed has no \x1b)
# Sum of the numbers in every match of $1.
n() { grep -oE -e "$1" <<<"$clean" | grep -oE '[0-9]+' | awk '{s += $1} END {print s + 0}'; }
has() { grep -qE -e "$1" <<<"$clean"; }

p='' f='' s=''
case ${LANGUAGE:-} in
  go)
    if has '"Action":"(pass|fail|skip)"'; then  # go test -json: one object per event, with "Test" when it is about a test
      events() { grep -E "\"Action\":\"$1\"" <<<"$clean" | grep -c '"Test":"'; }
      p=$(events pass) f=$(events fail) s=$(events skip)
    else has '--- (PASS|FAIL|SKIP)' && { p=$(grep -cE -- '^ *--- PASS' <<<"$clean"); f=$(grep -cE -- '^ *--- FAIL' <<<"$clean"); s=$(grep -cE -- '^ *--- SKIP' <<<"$clean"); }
    fi ;;
  rust | terraform) has '[0-9]+ passed' && { p=$(n '[0-9]+ passed'); f=$(n '[0-9]+ failed'); s=$(n '[0-9]+ (ignored|skipped)'); } ;;
  ruby)
    if has '[0-9]+ examples?, [0-9]+ failures?'; then
      t=$(n '[0-9]+ examples?,'); f=$(n '[0-9]+ failures?'); s=$(n '[0-9]+ pending'); p=$((t - f - s))
    elif has '[0-9]+ runs, [0-9]+ assertions'; then
      t=$(n '[0-9]+ runs,'); f=$(($(n '[0-9]+ failures,') + $(n '[0-9]+ errors,'))); s=$(n '[0-9]+ skips'); p=$((t - f - s))
    fi ;;
  dotnet)
    if has 'Passed: +[0-9]+, Skipped'; then  # vstest: "Passed!  - Failed:     0, Passed:     2, Skipped:     0, Total: ..."
      p=$(n 'Passed: +[0-9]+'); f=$(n 'Failed: +[0-9]+'); s=$(n 'Skipped: +[0-9]+')
    elif has 'Test summary: total: [0-9]+'; then  # Microsoft.Testing.Platform / terminal logger
      p=$(n 'succeeded: [0-9]+'); f=$(n 'failed: [0-9]+'); s=$(n 'skipped: [0-9]+')
    fi ;;
  node)
    if has '^(ℹ|#) tests [0-9]+'; then  # node --test (spec or tap reporter)
      p=$(n '^(ℹ|#) pass [0-9]+'); f=$(n '^(ℹ|#) fail [0-9]+'); s=$(($(n '^(ℹ|#) skipped [0-9]+') + $(n '^(ℹ|#) todo [0-9]+')))
    elif has '^ *Tests:? +[0-9]'; then  # jest "Tests:  1 failed, 4 passed, 5 total" / vitest "Tests  4 passed | 1 skipped (5)"
      clean=$(grep -E '^ *Tests:? +[0-9]' <<<"$clean")  # one line per package in a workspace
      p=$(n '[0-9]+ passed'); f=$(n '[0-9]+ failed'); s=$(n '[0-9]+ (skipped|todo)')
    fi ;;
  android)  # Gradle's JUnit XML reports under JUNIT_DIR written by this run
    t=0 f=0 s=0 found=''
    while IFS= read -r x; do
      [[ -n $x ]] || continue
      suite=$(grep -m1 -oE '<testsuite [^>]*>' "$x") || continue
      a() { grep -oE " $1=\"[0-9]+\"" <<<"$suite" | grep -oE '[0-9]+' || echo 0; }
      found=1 t=$((t + $(a tests))) f=$((f + $(a failures) + $(a errors))) s=$((s + $(a skipped)))
    done < <(find "${JUNIT_DIR:-/nonexistent}" -name 'TEST-*.xml' -newer "$start" 2>/dev/null)
    if [[ -n $found ]]; then p=$((t - f - s)); else f='' s=''; fi ;;
  ios)
    # Swift Testing: "✔ Test run with 12 tests in 2 suites passed after 0.1 seconds.", "✘ Test add() failed after ...".
    # XCTest: "Executed 5 tests, with 1 failure (0 unexpected) in 0.01 (0.02) seconds" after "Test Suite 'All tests' ..."
    # per test bundle; it says "Executed 0 tests" in a bundle that has only Swift Testing's.
    # With skipped tests: "Executed 5 tests, with 1 test skipped and 0 failures (0 unexpected) in ...".
    if has 'Executed [0-9]+ tests?, with ([0-9]+ tests? skipped and )?[0-9]+ failures?|Test run with [0-9]+ tests?'; then
      t=$(n 'Test run with [0-9]+ tests?')
      f=$(grep -vF 'Test run with' <<<"$clean" | grep -cE '^[^A-Za-z]*Test .* failed after ')
      s=$(grep -vE "^[^A-Za-z]*Test [Cc]ase '" <<<"$clean" | grep -cE '^[^A-Za-z]*Test .* skipped')  # XCTest's are in its totals
      p=$((t - f - s))
      all=$(awk '/Test Suite .(All|Selected) tests. (passed|failed)/ {w = 1; next} w && /Executed [0-9]+ tests?, with/ {print; w = 0}' <<<"$clean")
      clean=${all:-$(grep -E 'Executed [0-9]+ tests?, with ([0-9]+ tests? skipped and )?[0-9]+ failures?' <<<"$clean" | tail -1)}
      t=$(n 'Executed [0-9]+'); xf=$(n 'with [0-9]+ failures?|and [0-9]+ failures?'); xs=$(n '[0-9]+ tests? skipped')
      p=$((p + t - xf - xs)) f=$((f + xf)) s=$((s + xs))
    fi ;;
esac

# Runners that print no totals then: dotnet test with a filter, go test without -v.
nothing=''
if [[ -n $p ]]; then [[ $p != 0 || $f != 0 ]] || nothing=1
else
  case ${LANGUAGE:-} in
    android)  # Gradle writes no report then; UP-TO-DATE and FROM-CACHE have none either, but did run once
      t=$(grep -E '^> Task .*:test([A-Za-z0-9]*UnitTest)?( |$)' <<<"$clean")
      if [[ -n $t ]] && ! grep -qv ' NO-SOURCE$' <<<"$t"; then nothing=1; fi ;;
    dotnet) if has 'No test (matches the given testcase filter|is available)' && ! has '(Passed|succeeded): +[0-9]'; then nothing=1; fi ;;
    go)
      ran=$(grep -E '^(ok|FAIL)[[:space:]]' <<<"$clean" | grep -v '\[no tests to run\]')
      if [[ -z $ran ]] && has '\[no test(s to run| files)\]'; then nothing=1; fi ;;
  esac
fi
[[ -z $nothing ]] || echo "::warning::no ${LANGUAGE:-} test passed or failed: this stage checked nothing${s:+ ($s skipped)}. Is the filter, tag or directory right? Without such tests, skip the stage."
[[ ${COUNT_ONLY:-false} != true ]] || exit 0

cov=''
newer() { find . -maxdepth "$1" -name "$2" -newer "$start" -not -path '*/node_modules/*' -print -quit 2>/dev/null; }
go_profile=${RUNNER_TEMP:-/nonexistent}/ci-steps-go-cover.out
if [[ ${LANGUAGE:-} == go && $go_profile -nt $start ]]; then
  cov=$(go tool cover -func="$go_profile" 2>/dev/null | awk '/^total:/ {print $NF}')
elif r=$(newer 3 coverage-summary.json) && [[ -n $r ]]; then
  cov=$(jq -r '.total.lines.pct | tostring + "%"' "$r" 2>/dev/null)
elif r=$(newer 4 lcov.info) && [[ -n $r ]]; then
  cov=$(awk -F: '/^LF:/ {t += $2} /^LH:/ {h += $2} END {if (t) printf "%.1f%%", h * 100 / t}' "$r")
elif r=$(find . -maxdepth 3 -path '*coverage/.last_run.json' -newer "$start" -print -quit 2>/dev/null) && [[ -n $r ]]; then
  cov=$(jq -r '(.result.line // .result.covered_percent) | tostring + "%"' "$r" 2>/dev/null)
else
  for name in coverage.cobertura.xml cobertura.xml coverage.xml; do
    r=$(newer 6 "$name")
    [[ -n $r ]] || continue
    rate=$(grep -oE '<coverage [^>]*line-rate="[0-9.]+"' "$r" | grep -oE '[0-9.]+"$' | tr -d '"')
    [[ -n $rate ]] && cov=$(awk -v r="$rate" 'BEGIN {printf "%.1f%%", r * 100}') && break
  done
fi

[[ -n $p || -n $cov ]] || exit 0
echo "unit tests: ${p:-?} passed, ${f:-?} failed, ${s:-?} skipped; line coverage ${cov:-not reported}"
{
  echo "### Unit tests (${LANGUAGE:-?})"
  echo
  echo "| Passed | Failed | Skipped | Line coverage |"
  echo "|---|---|---|---|"
  echo "| ${p:-–} | ${f:-–} | ${s:-–} | ${cov:-–} |"
} >>"${GITHUB_STEP_SUMMARY:-/dev/null}"
exit 0
