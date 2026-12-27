#!/usr/bin/env bash
# Remove what build/ios installed: the signing keychain (and restore the search list), provisioning profiles, the API key.
set -uo pipefail
state=${RUNNER_TEMP:?}/ci-steps/ios
[[ -d $state ]] || exit 0
if [[ -f $state/keychain ]]; then
  if [[ -f $state/keychains ]]; then
    # shellcheck disable=SC2046
    security list-keychains -d user -s $(cat "$state/keychains") || echo "::warning::could not restore the keychain search list"
  fi
  security delete-keychain "$(cat "$state/keychain")" || echo "::warning::could not delete the signing keychain"
fi
if [[ -f $state/profiles ]]; then
  while IFS= read -r f; do [[ -n $f ]] && rm -f "$f"; done <"$state/profiles"
fi
rm -rf "$state"
echo "removed the signing keychain, profiles and keys"
