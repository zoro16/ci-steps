#!/usr/bin/env bash
# Step output forge=github|forgejo, for action conditions (code scanning exists only on GitHub). With WHAT set, warn
# on Forgejo that WHAT is skipped there.
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
f=$(forge)
echo "forge=$f" >>"$GITHUB_OUTPUT"
if [[ $f != github && -n ${WHAT:-} ]]; then echo "::warning::$WHAT: GitHub code scanning only, skipped on Forgejo (see the job summary instead)"; fi
