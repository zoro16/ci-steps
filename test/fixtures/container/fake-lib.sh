# shellcheck shell=bash
# Sourced by the fake aws, gcloud and az of test/container.sh: log the call (FAKE/calls); after the update, count the
# polls and stop a runaway loop (FAKE/runaway makes the fake sleep fail, which ends the script under test).
echo "$*" >>"$FAKE/calls"
updated() { [[ -f $FAKE/updated ]]; }
poll() { local k; k=$(($(cat "$FAKE/polls" 2>/dev/null || echo 0) + 1)); echo "$k" >"$FAKE/polls"; ((k < 60)) || { touch "$FAKE/runaway"; echo "runaway" >&2; exit 9; }; echo "$k"; }
arg() { local want=$1; shift; while (($#)); do [[ $1 == "$want" ]] && { echo "$2"; return; }; shift; done; }
