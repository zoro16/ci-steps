#!/usr/bin/env bash
# run-script.sh: run COMMAND if set, else `npm run $SCRIPT` when package.json defines it.
# OPTIONAL=true turns a missing script into a notice; FALLBACK runs instead when the script is missing.
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
cd "${WORKING_DIRECTORY:-.}"

if [[ -n ${COMMAND:-} ]]; then run_logged bash -euo pipefail -c "$COMMAND"; fi
: "${SCRIPT:?script is required}"
jq -e 'type == "object"' package.json >/dev/null 2>&1 || die "no readable package.json in $(pwd)"  # not "no such script"
if jq -e --arg s "$SCRIPT" '.scripts[$s]' package.json >/dev/null 2>&1; then run_logged npm run "$SCRIPT"; fi
if [[ -n ${FALLBACK:-} ]]; then echo "No '$SCRIPT' script; running: $FALLBACK"; run_logged bash -euo pipefail -c "$FALLBACK"; fi
if [[ ${OPTIONAL:-false} == true ]]; then echo "::notice::no '$SCRIPT' script in $(pwd)/package.json, skipping"; exit 0; fi
die "no '$SCRIPT' script in $(pwd)/package.json; add one or set the 'command' input"
