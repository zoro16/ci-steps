#!/usr/bin/env bash
# run.sh: in WORKING_DIRECTORY, run COMMAND if set, else DEFAULT. Used by the stage actions whose default is one command.
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
cd "${WORKING_DIRECTORY:-.}"
cmd=${COMMAND:-${DEFAULT:?DEFAULT is required}}
echo "+ $cmd"
run_logged bash -euo pipefail -c "$cmd"
