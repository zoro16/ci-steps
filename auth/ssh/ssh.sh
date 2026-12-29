#!/usr/bin/env bash
# Load SSH keys into an ssh-agent for this job, with the servers' host keys pinned, through an ssh config that
# ~/.ssh/config includes. A key whose comment names a repository gets a host alias of its own, and git rewrites that
# repository's URLs to it (GIT_CONFIG_* variables, so no git config file changes). auth/cleanup stops the agent,
# removes the include and blanks the variables.
# Env: PRIVATE_KEY (one or more keys), KNOWN_HOSTS (known_hosts lines; empty = GitHub's, from its API), GITHUB_TOKEN;
# CI_STEPS_PW_HOME (tests: the home directory ssh reads, instead of the account's).
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/common.sh"
set -euo pipefail
[[ -n ${PRIVATE_KEY:-} ]] || die "private-key is empty"
for c in ssh ssh-agent ssh-add ssh-keygen; do command -v "$c" >/dev/null || die "$c not found: install the OpenSSH client"; done
umask 077
dir=$(mktemp -d "$(state_dir)/ssh.XXXXXX")
known=$dir/known_hosts config=$dir/config

# Host keys: given, or GitHub's own (its API serves them over TLS; ssh-keyscan would trust whatever answers).
if [[ -n ${KNOWN_HOSTS:-} ]]; then
  printf '%s\n' "$KNOWN_HOSTS" | tr -d '\r' >"$known"
else
  server=${GITHUB_SERVER_URL:-https://github.com} api=${GITHUB_API_URL:-https://api.github.com}
  host=${server#*://} && host=${host%%/*}
  auth=()
  [[ -z ${GITHUB_TOKEN:-} ]] || auth=(-H "Authorization: Bearer $GITHUB_TOKEN")
  # Check the answer, not only curl's status: some curl builds (macOS 27's 8.14.1) exit 0 with -f --retry after a
  # refused connection or a 404.
  meta=$(curl -fsS --proto '=https' --retry 3 --connect-timeout 10 ${auth[@]+"${auth[@]}"} "$api/meta") && [[ -n $meta ]] \
    || die "could not read $host's host keys from $api/meta: set known-hosts"
  jq -r --arg h "$host" '(.ssh_keys // [])[] | "\($h) \(.)"' <<<"$meta" >"$known" || die "$api/meta isn't JSON: set known-hosts"
  [[ -s $known ]] || die "$api/meta lists no ssh_keys (not a GitHub server?): set known-hosts"
fi
# The Host patterns the pinned keys are for; hashed names (|1|...) can't be turned into one.
hosts=$(awk '!/^[[:space:]]*(#|$)/ { f = ($1 ~ /^@/) ? $2 : $1; n = split(f, h, ","); for (i = 1; i <= n; i++) print h[i] }' "$known" \
  | sed -E 's/^\[([^]]+)\]:[0-9]+$/\1/' | sort -u | tr '\n' ' ')
hosts=${hosts% }
[[ -n $hosts ]] || die "known-hosts has no host keys"
[[ $hosts != *'|'* ]] || die "known-hosts has hashed host names (|1|...): give the names in plain text"
fingerprints=$(ssh-keygen -l -f "$known" 2>&1) || die "known-hosts isn't in known_hosts format: $fingerprints"

# The agent; its socket path must stay under the ~104 bytes a Unix socket takes.
sock=$dir/agent.sock sockdir=''
if ((${#sock} > 100)); then sockdir=$(mktemp -d /tmp/ci-steps-ssh.XXXXXX) && sock=$sockdir/agent.sock; fi
eval "$(ssh-agent -s -a "$sock")" >/dev/null
echo "$SSH_AGENT_PID $sockdir" >>"$(state_dir)/ssh-agents"

# The keys, one PEM block each, added from files that are removed straight away.
awk -v d="$dir" '/^-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----$/ { n++; in_key = 1 }
  in_key { print > (d "/key." n) }
  /^-----END [A-Z0-9 ]*PRIVATE KEY-----$/ { if (in_key) close(d "/key." n); in_key = 0 }' \
  <<<"$(printf '%s\n' "$PRIVATE_KEY" | tr -d '\r')"
n=0
for f in "$dir"/key.*; do
  [[ -f $f ]] || continue
  n=$((n + 1))
  if ! out=$(SSH_ASKPASS_REQUIRE=never DISPLAY='' ssh-add -q "$f" 2>&1 </dev/null); then
    rm -f "$dir"/key.*
    case $out in
      *passphrase* | *incorrect*) die "key $n has a passphrase: give it without one (it is a secret already)" ;;
      *) die "key $n: ssh-add refused it: $out" ;;
    esac
  fi
  rm -f "$f"
done
((n > 0)) || die "private-key has no private key in it (-----BEGIN ... PRIVATE KEY-----)"

# Deploy keys: a key whose comment names a repository ([user@]host:owner/repo or ssh://[user@]host[:port]/owner/repo)
# is offered for that repository only, through a host alias of its own that git's URL rewrites lead to. The servers'
# own names get the other keys only: a deploy key offered there would log in, then be refused the repository.
rules=() aliases='' general=''
i=0
seg='[A-Za-z0-9._-]+'
while read -r type blob comment; do
  i=$((i + 1))
  c=${comment%.git} user=git port='' repo=''
  if [[ $c =~ ^ssh://(($seg)@)?([A-Za-z0-9.-]+)(:([0-9]+))?/($seg(/$seg)+)$ ]]; then
    user=${BASH_REMATCH[2]:-git} h=${BASH_REMATCH[3]} port=${BASH_REMATCH[5]} repo=${BASH_REMATCH[6]}
  elif [[ $c =~ ^(($seg)@)?([A-Za-z0-9.-]+):($seg(/$seg)+)$ ]]; then
    user=${BASH_REMATCH[2]:-git} h=${BASH_REMATCH[3]} repo=${BASH_REMATCH[4]}
  fi
  printf '%s %s %s\n' "$type" "$blob" "$comment" >"$dir/key-$i.pub"
  if [[ -z $repo ]]; then
    general+="  IdentityFile $dir/key-$i.pub
"
    echo "Key $i: for every repository on $hosts (${comment:-no comment})"
    continue
  fi
  [[ $port == 22 ]] && port=''
  # ssh looks a host key up under HostKeyAlias as it is, without the port.
  alias="ci-steps-$i.$h" hostkey=$h
  [[ -z $port ]] || hostkey="[$h]:$port"
  ssh-keygen -F "$hostkey" -f "$known" >/dev/null || die "key $i is for $hostkey, and known-hosts has no host key for it"
  aliases+="Host $alias
  HostName $h
${port:+  Port $port
}  HostKeyAlias $hostkey
  User $user
  IdentityFile $dir/key-$i.pub
  IdentitiesOnly yes
  IdentityAgent $sock
  UserKnownHostsFile $known
  StrictHostKeyChecking yes
"
  # Each URL form keeps its own (scp-style paths are relative, ssh:// ones absolute; forges take both). These match by
  # prefix: acme/lib's rewrite also takes acme/lib-core, unless acme/lib-core has a deploy key of its own.
  rules+=("url.$user@$alias:$repo.insteadOf" "$user@$h:$repo")
  rules+=("url.ssh://$user@$alias/$repo.insteadOf" "ssh://$user@$h${port:+:$port}/$repo")
  rules+=("url.$user@$alias:$repo.insteadOf" "https://$h/$repo")
  echo "Key $i: deploy key for $h${port:+:$port}/$repo"
done <<<"$(SSH_AUTH_SOCK=$sock ssh-add -L)"

{
  echo "# ci-steps auth/ssh, run ${GITHUB_RUN_ID:-local}: removed by auth/cleanup"
  printf '%s' "$aliases"
  echo "Host $hosts"
  echo "  IdentityAgent $sock"
  printf '%s' "$general"
  echo "  IdentitiesOnly yes"
  echo "  UserKnownHostsFile $known"
  echo "  StrictHostKeyChecking yes"
} >"$config"
# ssh reads ~/.ssh/config from the account's home directory, not $HOME: in a container job they differ (/root and
# /github/home). Include the config from both. Include must come first: ssh uses the first value it finds for each option.
for home in "$HOME" "$(ssh_home)"; do
  [[ -n $home ]] || continue
  mkdir -p "$home/.ssh" && chmod 700 "$home/.ssh"
  if ! grep -qxF "Include $config" "$home/.ssh/config" 2>/dev/null; then
    { printf 'Include %s\n' "$config"; cat "$home/.ssh/config" 2>/dev/null || true; } >"$home/.ssh/config.new" && mv "$home/.ssh/config.new" "$home/.ssh/config"
  fi
done
echo "$config" >>"$(state_dir)/ssh-includes"

export_var SSH_AUTH_SOCK "$sock"
# cargo's own git client reads neither ~/.ssh/config nor this agent's host aliases: have it run git.
export_var CARGO_NET_GIT_FETCH_WITH_CLI true
if ((${#rules[@]})); then
  count=${GIT_CONFIG_COUNT:-0}
  [[ $count =~ ^[0-9]+$ ]] || die "GIT_CONFIG_COUNT is '$count', not a number"
  for ((j = 0; j < ${#rules[@]}; j += 2)); do
    export_var "GIT_CONFIG_KEY_$count" "${rules[j]}"
    export_var "GIT_CONFIG_VALUE_$count" "${rules[j + 1]}"
    count=$((count + 1))
  done
  export_var GIT_CONFIG_COUNT "$count"
fi
{ echo "auth-sock=$sock"; echo "known-hosts=$known"; } >>"$GITHUB_OUTPUT"
echo "ssh-agent with $n key(s); host keys pinned for $hosts:"
printf '  %s\n' "${fingerprints//$'\n'/$'\n'  }"
