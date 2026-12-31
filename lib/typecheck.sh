#!/usr/bin/env bash
# Type check a TypeScript project that has no script for it (static-analysis/node), with the project's own tsc.
# A tsconfig.json with "references" is a list of projects: plain tsc checks only the files the list itself names, often
# none, and passes. tsc --build checks them all; it also writes what those projects are configured to emit.
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
# tsc prints the config as plain JSON; the file itself may have comments. When it can't, the check below says why.
references=$(npx --no-install tsc --showConfig 2>/dev/null | jq -r '.references // [] | length' 2>/dev/null) || references=0
args=(--noEmit); if [[ ${references:-0} != 0 ]]; then args=(--build); fi
echo "+ tsc ${args[*]}"
exec npx --no-install tsc "${args[@]}"
