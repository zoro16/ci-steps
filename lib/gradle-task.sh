#!/usr/bin/env bash
# Run Android Lint (TASK=lint) or the JVM unit tests (TASK=test) of MODULE for VARIANT, after preparing the native
# project for the framework. Outputs the project directory, and the SARIF report or the JUnit XML directory.
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
# shellcheck source=lib/mobile.sh
source "$(dirname "${BASH_SOURCE[0]}")/mobile.sh"
cd "${WORKING_DIRECTORY:-.}"
MODULE=${MODULE:-app} VARIANT=${VARIANT:-debug}
[[ $MODULE =~ ^[A-Za-z0-9_.-]+$ ]] || die "module must be a Gradle project name, got '$MODULE'"
[[ $VARIANT =~ ^[A-Za-z0-9]+$ ]] || die "variant must be letters and digits, got '$VARIANT'"
framework=${FRAMEWORK:-auto}
[[ $framework == auto ]] && framework=$(mobile_framework)
mobile_check_framework "$framework"
mobile_prepare android "$framework" ''
dir=$(android_dir "$framework")
if [[ $dir == . ]]; then echo "project-dir=${WORKING_DIRECTORY:-.}"; else echo "project-dir=${WORKING_DIRECTORY:-.}/$dir"; fi >>"$GITHUB_OUTPUT"
read -ra extra <<<"${GRADLE_ARGS:-}"
v=$(capitalize "$VARIANT")
case ${TASK:?} in
  lint)
    sarif=$dir/$MODULE/build/reports/lint-results-$VARIANT.sarif
    rm -f "$sarif"
    status=0
    CI_STEPS_LINT_SARIF=true gradle_run "$dir" ":$MODULE:lint$v" ${extra[@]+"${extra[@]}"} || status=$?
    if [[ -f $sarif ]]; then echo "sarif=$(cd "$(dirname "$sarif")" && pwd)/$(basename "$sarif")" >>"$GITHUB_OUTPUT"
    else echo "::warning::Android Lint wrote no SARIF report ($sarif)"; fi
    exit "$status" ;;
  test)
    echo "junit-dir=$(cd "$dir" && pwd)/$MODULE/build/test-results/test${v}UnitTest" >>"$GITHUB_OUTPUT"
    run_logged gradle_run "$dir" ":$MODULE:test${v}UnitTest" ${extra[@]+"${extra[@]}"} ;;
  *) die "TASK must be lint or test" ;;
esac
