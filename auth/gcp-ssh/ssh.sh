#!/usr/bin/env bash
# OS Login key + IAP ProxyCommand ssh config for the listed VMs. gcloud must already be authenticated (auth/gcp).
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/common.sh"
set -euo pipefail
: "${PROJECT:?}" "${ZONE:?}" "${INSTANCES:?}" "${TTL:?}"
[[ $TTL =~ ^[0-9]+[smhd]$ ]] || die "ttl must look like 30m or 1h, not '$TTL'"
read -ra vms <<<"${INSTANCES//$'\n'/ }"
(( ${#vms[@]} )) || die "no instances"
for vm in "${vms[@]}"; do [[ $vm =~ ^[a-z]([-a-z0-9]*[a-z0-9])?$ ]] || die "not a VM name: '$vm'"; done

dir=$(state_dir)/ssh && mkdir -p "$dir" && chmod 700 "$dir"
key=$dir/id_ed25519
[[ -f $key ]] || ssh-keygen -q -t ed25519 -N '' -C "ci-steps-${GITHUB_RUN_ID:-local}" -f "$key"
profile=$(gcloud compute os-login ssh-keys add --key-file "$key.pub" --ttl "$TTL" --format json) \
  || die "could not add the OS Login key (is gcloud authenticated as a service account? run auth/gcp first)"
echo "$key.pub" >>"$(state_dir)/oslogin-keys"
user=$(jq -r '[.loginProfile.posixAccounts[]? | select(.primary == true) | .username][0] // .loginProfile.posixAccounts[0].username // empty' <<<"$profile")
[[ -n $user ]] || die "OS Login returned no username"

known=$dir/known_hosts config=$dir/config
for vm in "${vms[@]}"; do
  # Host keys the VM's guest agent published; without them the first connection is trusted (warned).
  keys=$(gcloud compute instances get-guest-attributes "$vm" --project "$PROJECT" --zone "$ZONE" \
    --query-path hostkeys/ --format json 2>/dev/null | jq -r '.[] | "\(.key) \(.value)"' || true)
  if [[ -n $keys ]]; then
    while IFS= read -r k; do echo "$vm $k"; done <<<"$keys" >>"$known"
    check=yes
  else
    echo "::warning::$vm publishes no host keys (guest attributes off): trusting its key on first use"
    check=accept-new
  fi
  cat >>"$config" <<CONF
Host $vm
  HostName $vm
  User $user
  IdentityFile $key
  IdentitiesOnly yes
  UserKnownHostsFile $known
  StrictHostKeyChecking $check
  ProxyCommand gcloud compute start-iap-tunnel $vm 22 --listen-on-stdin --project $PROJECT --zone $ZONE --verbosity warning
  ServerAliveInterval 30
CONF
done
mkdir -p ~/.ssh && chmod 700 ~/.ssh
# Include must come first: ssh uses the first value it finds for each option.
if ! grep -qxF "Include $config" ~/.ssh/config 2>/dev/null; then
  { printf 'Include %s\n' "$config"; cat ~/.ssh/config 2>/dev/null || true; } >~/.ssh/config.new && mv ~/.ssh/config.new ~/.ssh/config
fi
echo "$config" >>"$(state_dir)/ssh-includes"
{ echo "user=$user"; echo "ssh-config=$config"; } >>"$GITHUB_OUTPUT"
echo "ssh as $user (OS Login, key valid $TTL) to: ${vms[*]}"
