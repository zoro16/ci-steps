#!/usr/bin/env bash
# Undo what ci-steps auth actions did in this job: revoke Vault/OpenBao tokens, docker logout, az logout, kdestroy,
# remove OS Login keys and ssh includes, blank exported env vars (incl. AWS/ARM/GCP ones), wipe state (kubeconfig,
# keytab, CA files, ssh keys).
# Never fails the job: problems are reported as warnings.
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/common.sh"
dir=$(state_dir)

if [[ -f $dir/vault-tokens ]]; then
  while IFS=$'\x1f' read -r url ns ca token; do
    args=(-sS -o /dev/null -w '%{http_code}' --connect-timeout 10 -X POST -H "X-Vault-Token: $token")
    [[ -n $ns ]] && args+=(-H "X-Vault-Namespace: $ns")
    [[ -n $ca ]] && args+=(--cacert "$ca")
    code=$(curl "${args[@]}" "$url/v1/auth/token/revoke-self") || code=000
    if [[ $code == 204 ]]; then echo "Revoked token at $url"; else echo "::warning::could not revoke token at $url (HTTP $code)"; fi
  done <"$dir/vault-tokens"
fi

if [[ -f $dir/docker-registries ]]; then
  sort -u "$dir/docker-registries" | while IFS= read -r host; do
    if docker logout "$host" >/dev/null 2>&1; then echo "Logged out of $host"; else echo "::warning::docker logout $host failed"; fi
  done
fi

if [[ -f $dir/azure ]]; then
  az logout >/dev/null 2>&1 || true
  az account clear >/dev/null 2>&1 || true
  echo "Logged out of Azure"
fi

if [[ -f $dir/kerberos ]]; then
  if KRB5CCNAME="FILE:$dir/krb5cc" KRB5_CONFIG="$dir/krb5.conf" kdestroy 2>/dev/null; then echo "Destroyed Kerberos tickets"
  else echo "::warning::kdestroy failed"; fi
fi

if [[ -f $dir/oslogin-keys ]]; then
  sort -u "$dir/oslogin-keys" | while IFS= read -r pub; do
    if gcloud compute os-login ssh-keys remove --key-file "$pub" >/dev/null 2>&1; then echo "Removed OS Login key $(basename "$pub")"
    else echo "::warning::could not remove OS Login key $(basename "$pub"); it expires with its ttl"; fi
  done
fi

if [[ -f $dir/ssh-includes ]]; then
  sort -u "$dir/ssh-includes" | while IFS= read -r f; do
    [[ -f ~/.ssh/config ]] || continue
    # No sed -i: GNU and BSD (macOS) sed disagree on it. grep exits 1 when no line is left, 2 on an error; rewrite the
    # file in place so it keeps its mode.
    if { grep -vxF "Include $f" ~/.ssh/config || [[ $? == 1 ]]; } >"$dir/ssh-config"; then
      cat "$dir/ssh-config" >~/.ssh/config
    else
      echo "::warning::could not remove 'Include $f' from ~/.ssh/config"
    fi
  done
  echo "Removed ssh config includes"
fi

if [[ -f $dir/exported ]]; then
  sort -u "$dir/exported" | while IFS= read -r name; do echo "$name=" >>"$GITHUB_ENV"; done
  echo "Blanked $(sort -u "$dir/exported" | wc -l | tr -d " ") exported variable(s)"
fi

rm -rf "$dir"
