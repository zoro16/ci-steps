#!/usr/bin/env bash
# Run a caller-supplied command that prints {"ENV_NAME": "value", ...} on stdout; mask and export each value.
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/common.sh"

: "${RUN:?run is required}"
# stdout is captured, never echoed: it holds the credentials. stderr passes through for diagnostics.
out=$(bash -euo pipefail -c "$RUN") || die "credential command failed (exit $?)"
jq -e 'type == "object" and all(.[]; type == "string" or type == "number" or type == "boolean")' <<<"$out" >/dev/null 2>&1 \
  || die "credential command must print a JSON object of scalar values on stdout"

while IFS= read -r -d '' name && IFS= read -r -d '' value; do
  export_secret "$name" "$value"
  echo "Exported $name"
done < <(jq -j 'to_entries[] | .key, "\u0000", (.value | tostring), "\u0000"' <<<"$out")
