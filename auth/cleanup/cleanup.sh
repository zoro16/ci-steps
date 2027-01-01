#!/usr/bin/env bash
# Undo what ci-steps auth actions did in this job: revoke Vault/OpenBao tokens, docker logout, az logout, kdestroy,
# remove OS Login keys, stop ssh-agents, remove ssh includes and the ~/.oci/config link, blank exported env vars (incl.
# AWS/ARM/GCP/OCI ones), remove files auth/dependencies wrote, wipe state (kubeconfig, keytab, CA files, ssh and OCI keys).
# Never fails the job: problems are reported as warnings.
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/common.sh"
dir=$(state_dir)

if [[ -f $dir/vault-tokens ]]; then
  while IFS=$'\x1f' read -r url ns ca token cert key; do
    args=(-sS -o /dev/null -w '%{http_code}' --connect-timeout 10 -X POST -H @-)  # the token, on stdin
    [[ -n $ns ]] && args+=(-H "X-Vault-Namespace: $ns")
    [[ -n $ca ]] && args+=(--cacert "$ca")
    [[ -z $cert ]] || args+=(--cert "$cert" --key "$key")
    code=$(curl "${args[@]}" "$url/v1/auth/token/revoke-self" <<<"X-Vault-Token: $token") || code=000
    if [[ $code == 204 ]]; then echo "Revoked token at $url"; else echo "::warning::could not revoke token at $url (HTTP $code)"; fi
  done <"$dir/vault-tokens"
fi

if [[ -f $dir/docker-registries ]]; then
  sort -u "$dir/docker-registries" | while IFS= read -r host; do
    if docker logout "$host" >/dev/null 2>&1; then echo "Logged out of $host"; else echo "::warning::docker logout $host failed"; fi
  done
fi

if [[ -f $dir/azure ]]; then
  # The job's own login (auth/azure), also when it failed: never the runner user's ~/.azure.
  AZURE_CONFIG_DIR=$dir/azure-cli az logout >/dev/null 2>&1 || true
  AZURE_CONFIG_DIR=$dir/azure-cli az account clear >/dev/null 2>&1 || true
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

if [[ -f $dir/ssh-agents ]]; then
  while read -r pid sockdir; do
    # Only an ssh-agent this job started: a pid can be reused once its process is gone.
    if [[ $(proc_name "$pid") == *ssh-agent* ]] && kill "$pid" 2>/dev/null; then
      echo "Stopped ssh-agent $pid"
    fi
    [[ -z $sockdir || $sockdir != /tmp/ci-steps-ssh.* ]] || rm -rf "$sockdir"
  done <"$dir/ssh-agents"
fi

if [[ -f $dir/ssh-includes ]]; then
  # From $HOME's ssh config and from the one ssh reads (the account's home, in a container job).
  pw_home=$(ssh_home)
  sort -u "$dir/ssh-includes" | while IFS= read -r f; do
    for cfg in ~/.ssh/config ${pw_home:+"$pw_home/.ssh/config"}; do
      [[ -f $cfg ]] || continue
      # No sed -i: GNU and BSD (macOS) sed disagree on it. grep exits 1 when no line is left, 2 on an error; rewrite the
      # file in place so it keeps its mode.
      if { grep -vxF "Include $f" "$cfg" || [[ $? == 1 ]]; } >"$dir/ssh-config"; then
        cat "$dir/ssh-config" >"$cfg"
      else
        echo "::warning::could not remove 'Include $f' from $cfg"
      fi
    done
  done
  echo "Removed ssh config includes"
fi

if [[ -f $dir/oci-links ]]; then
  sort -u "$dir/oci-links" | while IFS= read -r l; do
    # Only the link auth/oci made: one that still points into this job's state directory.
    if [[ -L $l && $(readlink "$l") == "$dir"/* ]]; then rm -f "$l" && echo "Removed $l"; fi
  done
fi

if [[ -f $dir/written-files ]]; then
  # What auth/dependencies wrote into the project.
  sort -u "$dir/written-files" | while IFS= read -r f; do rm -f "$f" && echo "Removed ${f##*/}"; done
fi

if [[ -f $dir/exported ]]; then
  sort -u "$dir/exported" | while IFS= read -r name; do echo "$name=" >>"$GITHUB_ENV"; done
  echo "Blanked $(sort -u "$dir/exported" | wc -l | tr -d " ") exported variable(s)"
fi

rm -rf "$dir"
