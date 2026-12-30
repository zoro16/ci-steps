#!/usr/bin/env bash
# run.sh: in WORKING_DIRECTORY, run COMMAND if set, else DEFAULT. Used by the stage actions whose default is one command.
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
lib=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
cd "${WORKING_DIRECTORY:-.}"
cmd=${COMMAND:-${DEFAULT:?DEFAULT is required}}
echo "+ $cmd"
[[ -n ${COUNT_TESTS:-} ]] || run_logged bash -euo pipefail -c "$cmd"  # doesn't return
# COUNT_TESTS, a language: warn when its test runner says that no test ran (lib/test-summary.sh).
TEST_LOG=$(mktemp "${RUNNER_TEMP:-/tmp}/ci-steps-tests.XXXXXX"); export TEST_LOG
rc=0
(run_logged bash -euo pipefail -c "$cmd") || rc=$?
[[ $rc != 0 ]] || LANGUAGE=$COUNT_TESTS WORKING_DIRECTORY=. COUNT_ONLY=true "$lib/test-summary.sh"
rm -f "$TEST_LOG" "$TEST_LOG.start"
exit "$rc"
