#!/usr/bin/env bash
# auth/ssh and its cleanup, without a server: the keys in the agent, what ssh would do (ssh -G reads the config the
# action wrote without connecting), git's URL rewrites for a deploy key (through a fake ssh), the refusals, and
# auth/cleanup stopping the agent and removing the includes. The self-test's ssh job clones from a real sshd.
# shellcheck disable=SC2015 # "check && ok || bad": ok and bad always succeed, so only one of them runs
set -euo pipefail
cd "$(dirname "$0")/.."
root=$PWD
for c in ssh ssh-agent ssh-add ssh-keygen git; do command -v "$c" >/dev/null || { echo "test/ssh.sh needs $c"; exit 1; }; done
# proc_name, as auth/cleanup uses it.
eval "$(sed -n '/^proc_name() {$/,/^}$/p' lib/common.sh)"
t=$(mktemp -d)
agents=()
# Stop any agent a failed check left behind (only those this test started), then remove the files.
finish() {
  local p
  for p in ${agents[@]+"${agents[@]}"}; do [[ $(proc_name "$p") == *ssh-agent* ]] && kill "$p" 2>/dev/null; done
  rm -rf "$t"
}
trap finish EXIT
n=0 checks=0
ok() { checks=$((checks + 1)); echo "✓ $1"; }
bad() { checks=$((checks + 1)); n=$((n + 1)); echo "✗ $1"; }

key() { ssh-keygen -q -t "$1" -N "${3:-}" -C "$2" -f "$t/$4" ${5:+-m "$5"} </dev/null; }
key ed25519 '' '' general
key ed25519 git@github.com:acme/lib.git '' deploy
key ed25519 ssh://git@git.example.test:2222/acme/tools.git '' deploy_port
key ed25519 git@gitlab.example.com:group/sub/repo.git '' deploy_nested
key rsa '' '' pem PEM
key ed25519 '' 'a passphrase' locked
ssh-keygen -q -t ed25519 -N '' -C host -f "$t/hostkey"
hostkey=$(cut -d' ' -f1,2 "$t/hostkey.pub")
KNOWN="github.com $hostkey
[127.0.0.1]:2222 $hostkey
[git.example.test]:2222 $hostkey
gitlab.example.com $hostkey"

# run SCRIPT VAR=VALUE...: an action script in a fresh job (temp HOME, account home and RUNNER_TEMP).
new_job() { rm -rf "$t/job" && mkdir -p "$t/job/home" "$t/job/pw" "$t/job/rt" && : >"$t/job/env" && : >"$t/job/out"; }
run() {
  local script=$1; shift
  env -i PATH="$PATH" HOME="$t/job/home" CI_STEPS_PW_HOME="$t/job/pw" RUNNER_TEMP="$t/job/rt" GITHUB_ENV="$t/job/env" \
    GITHUB_OUTPUT="$t/job/out" GITHUB_RUN_ID=7 GITHUB_API_URL=https://127.0.0.1:9 "$@" "$BASH" "$root/$script" >"$t/job/log" 2>&1
}
# env_get NAME: the last value the job exported for NAME.
env_get() { awk -v n="$1" 'd != "" { if ($0 == d) { d = ""; v = buf; buf = "" } else buf = buf (buf == "" ? "" : "\n") $0; next }
  index($0, n "<<") == 1 { d = substr($0, length(n) + 3); buf = ""; next } index($0, n "=") == 1 { v = substr($0, length(n) + 2) }
  END { printf "%s", v }' "$t/job/env"; }
said() { grep -qF -- "$1" "$t/job/log"; }
remember_agent() {
  local p
  [[ -f $t/job/rt/ci-steps/ssh-agents ]] || return 0
  p=$(awk '{ print $1 }' "$t/job/rt/ci-steps/ssh-agents" | tail -1)
  [[ -z $p ]] || agents+=("$p")
}

# --- five keys: two for everything (one an RSA key in PEM format), deploy keys for acme/lib, for acme/tools on port
# 2222 and for a nested GitLab path; with text around and between them, as a pasted secret can have
new_job
keys="$(cat "$t/general")
some text between keys
$(cat "$t/deploy" "$t/pem" "$t/deploy_port" "$t/deploy_nested")"
if run auth/ssh/ssh.sh PRIVATE_KEY="$keys" KNOWN_HOSTS="$KNOWN"; then ok "five keys loaded"
else bad "auth/ssh failed: $(cat "$t/job/log")"; fi
remember_agent
sock=$(env_get SSH_AUTH_SOCK) config=$(sed -n 's/^Include //p' "$t/job/home/.ssh/config" | head -1)
if [[ $(SSH_AUTH_SOCK=$sock ssh-add -l 2>/dev/null | wc -l | tr -d ' ') == 5 ]]; then ok "the agent holds the five keys"
else bad "agent: $(SSH_AUTH_SOCK=$sock ssh-add -l 2>&1)"; fi
grep -qxF "Include $config" "$t/job/pw/.ssh/config" && ok "the config is included from \$HOME and from the account's home" || bad "no include in the account's home"
alias=$(sed -n 's/^Key \([0-9]*\): deploy key for github.com\/acme\/lib$/ci-steps-\1.github.com/p' "$t/job/log")
g=$(ssh -T -F "$t/job/home/.ssh/config" -G "${alias:-none}" 2>&1)
if [[ -n $alias ]] && grep -qx 'hostname github.com' <<<"$g" && grep -qx 'hostkeyalias github.com' <<<"$g" && grep -qx 'identitiesonly yes' <<<"$g" \
  && grep -q '^identityfile .*/key-[0-9]*.pub$' <<<"$g" && grep -qx 'stricthostkeychecking true' <<<"$g" && grep -qx "identityagent $sock" <<<"$g"; then
  ok "the deploy key gets $alias: github.com, its key only, host key pinned"
else bad "deploy key alias '$alias': $(grep -E '^(hostname|hostkeyalias|identit|stricthost)' <<<"$g" | tr '\n' ' ')"; fi
g=$(ssh -T -F "$t/job/home/.ssh/config" -G github.com)
if grep -qx "userknownhostsfile $(dirname "$config")/known_hosts" <<<"$g" && grep -qx 'stricthostkeychecking true' <<<"$g"; then
  ok "github.com: only the pinned host keys, strictly"
else bad "github.com: $(grep -E '^(userknownhosts|stricthost)' <<<"$g" | tr '\n' ' ')"; fi
ids=$(grep '^identityfile ' <<<"$g" | sed 's|.*/||' | tr '\n' ' ')
if [[ $ids == 'key-1.pub key-3.pub ' ]] && grep -qx 'identitiesonly yes' <<<"$g"; then
  ok "github.com is offered the two general keys only, not the deploy keys"
else bad "github.com offers: $ids"; fi
alias_p=$(sed -n 's|^Key \([0-9]*\): deploy key for git.example.test:2222/acme/tools$|ci-steps-\1.git.example.test|p' "$t/job/log")
g=$(ssh -T -F "$t/job/home/.ssh/config" -G "${alias_p:-none}" 2>&1)
if [[ -n $alias_p ]] && grep -qx 'port 2222' <<<"$g" && grep -qxF 'hostkeyalias [git.example.test]:2222' <<<"$g"; then
  ok "a deploy key on port 2222: the alias has the port, and the host key is looked up as [host]:2222"
else bad "port alias '$alias_p': $(grep -E '^(port|hostkeyalias)' <<<"$g" | tr '\n' ' ')"; fi
grep -qF 'deploy key for gitlab.example.com/group/sub/repo' "$t/job/log" && ok "a nested GitLab path is a deploy key's repository" || bad "nested path not read"
g=$(ssh -T -F "$t/job/home/.ssh/config" -G -p 2222 127.0.0.1)
grep -qx "userknownhostsfile $(dirname "$config")/known_hosts" <<<"$g" && ok "a [host]:port entry pins that host" || bad "127.0.0.1: $(grep '^userknownhosts' <<<"$g")"
g=$(ssh -T -F "$t/job/home/.ssh/config" -G other.example.com)
grep -q "userknownhostsfile $(dirname "$config")/known_hosts" <<<"$g" && bad "another host got the pinned file" || ok "hosts without pinned keys keep the user's own ssh settings"
[[ $(env_get CARGO_NET_GIT_FETCH_WITH_CLI) == true ]] && ok "cargo uses git, so the ssh config applies" || bad "CARGO_NET_GIT_FETCH_WITH_CLI"

# git rewrites the deploy key's repository, in each URL form, to the alias; nothing else.
printf '#!/bin/sh\necho "$*" >>"%s"\nexit 1\n' "$t/ssh-calls" >"$t/fakessh"
chmod +x "$t/fakessh"
git_env=(GIT_CONFIG_COUNT="$(env_get GIT_CONFIG_COUNT)")
for ((i = 0; i < $(env_get GIT_CONFIG_COUNT); i++)); do git_env+=("GIT_CONFIG_KEY_$i=$(env_get "GIT_CONFIG_KEY_$i")" "GIT_CONFIG_VALUE_$i=$(env_get "GIT_CONFIG_VALUE_$i")"); done
# URL | the ssh command git runs (fake ssh: git passes the port, the host, and the command). The rewrites match by
# prefix, as git's insteadOf does: acme/tools-core goes through acme/tools's alias (the documented limit).
while IFS='|' read -r u want; do
  : >"$t/ssh-calls"
  env "${git_env[@]}" GIT_SSH_COMMAND="$t/fakessh" GIT_SSH_VARIANT=ssh GIT_TERMINAL_PROMPT=0 git ls-remote "$u" >/dev/null 2>&1 || true
  got=$(head -1 "$t/ssh-calls" | sed 's/^-o SendEnv=GIT_PROTOCOL //')
  [[ $got == "$want" ]] && ok "$u -> ssh $got" || bad "$u -> ssh '$got', not '$want'"
done <<EOF
git@github.com:acme/lib.git|git@$alias git-upload-pack 'acme/lib.git'
ssh://git@github.com/acme/lib|git@$alias git-upload-pack '/acme/lib'
https://github.com/acme/lib|git@$alias git-upload-pack 'acme/lib'
git@github.com:acme/other.git|git@github.com git-upload-pack 'acme/other.git'
ssh://git@git.example.test:2222/acme/tools.git|git@$alias_p git-upload-pack '/acme/tools.git'
git@git.example.test:acme/tools.git|git@$alias_p git-upload-pack 'acme/tools.git'
ssh://git@git.example.test/acme/tools.git|git@git.example.test git-upload-pack '/acme/tools.git'
ssh://git@git.example.test:2222/acme/tools-core.git|git@$alias_p git-upload-pack '/acme/tools-core.git'
EOF

# A user's key whose comment names an owner: that owner's https URLs go through it (Go and Terraform ask over https),
# a deploy key of one of its repositories still comes first, and everything else stays as it is.
first=$(env_get GIT_CONFIG_COUNT)
ssh-keygen -q -t ed25519 -N '' -C git@github.com:acme -f "$t/owner" </dev/null
run auth/ssh/ssh.sh PRIVATE_KEY="$(cat "$t/owner" "$t/deploy")" KNOWN_HOSTS="$KNOWN" GIT_CONFIG_COUNT='' || bad "owner key: $(tail -3 "$t/job/log")"
remember_agent
owner=$(sed -n 's|^Key \([0-9]*\): https URLs of github.com/acme use it too$|ci-steps-\1.github.com|p' "$t/job/log")
lib=$(sed -n 's|^Key \([0-9]*\): deploy key for github.com/acme/lib$|ci-steps-\1.github.com|p' "$t/job/log")
git_env=(GIT_CONFIG_COUNT="$(env_get GIT_CONFIG_COUNT)")
for ((i = 0; i < $(env_get GIT_CONFIG_COUNT); i++)); do git_env+=("GIT_CONFIG_KEY_$i=$(env_get "GIT_CONFIG_KEY_$i")" "GIT_CONFIG_VALUE_$i=$(env_get "GIT_CONFIG_VALUE_$i")"); done
while IFS='|' read -r u want; do
  got=$(env "${git_env[@]}" git ls-remote --get-url "$u")
  [[ -n $owner && $got == "$want" ]] && ok "owner key: $u -> $got" || bad "owner key '$owner': $u -> '$got', not '$want'"
done <<EOF
https://github.com/acme/mod.git|git@$owner:acme/mod.git
git@github.com:acme/mod|git@$owner:acme/mod
ssh://git@github.com/acme/mod|ssh://git@$owner/acme/mod
https://github.com/acme/lib|git@$lib:acme/lib
https://github.com/acme-tools/x|https://github.com/acme-tools/x
https://x-access-token@github.com/acme/mod|https://x-access-token@github.com/acme/mod
EOF
g=$(ssh -T -F "$t/job/home/.ssh/config" -G github.com | grep '^identityfile ' | sed 's|.*/||' | tr '\n' ' ')
[[ $g == *key-* ]] && ok "github.com is still offered it" || bad "github.com offers: $g"

# A second auth/ssh in the same job adds its rewrites after the first one's.
first=$(env_get GIT_CONFIG_COUNT)
run auth/ssh/ssh.sh PRIVATE_KEY="$(cat "$t/deploy")" KNOWN_HOSTS="$KNOWN" GIT_CONFIG_COUNT="$first" || bad "second auth/ssh: $(tail -3 "$t/job/log")"
remember_agent
[[ $(env_get GIT_CONFIG_COUNT) == $((first + 3)) && -n $(env_get "GIT_CONFIG_KEY_$first") ]] && ok "a second auth/ssh appends its rewrites" || bad "second run: GIT_CONFIG_COUNT=$(env_get GIT_CONFIG_COUNT)"

# --- auth/cleanup
pids=$(awk '{ print $1 }' "$t/job/rt/ci-steps/ssh-agents" | tr '\n' ' ')
run auth/cleanup/cleanup.sh || bad "cleanup failed: $(cat "$t/job/log")"
alive=''
for p in $pids; do [[ $(proc_name "$p") != *ssh-agent* ]] || alive+=" $p"; done
[[ -z $alive ]] && said 'Stopped ssh-agent' && ok "cleanup stops the agents" || bad "agents still running:$alive"
if ! grep -q 'ci-steps' "$t/job/home/.ssh/config" "$t/job/pw/.ssh/config"; then ok "cleanup removes the includes from both homes"
else bad "includes left: $(cat "$t/job/home/.ssh/config" "$t/job/pw/.ssh/config")"; fi
[[ -z $(env_get SSH_AUTH_SOCK) && -z $(env_get GIT_CONFIG_COUNT) ]] && ok "cleanup blanks SSH_AUTH_SOCK and the git rewrites" || bad "variables left"

# --- refusals
for c in "locked|has a passphrase" "none|has no private key" "hashed|hashed host names" "badhosts|known_hosts format" "nohosts|could not read" \
  "unpinned|is for [git.example.test]:2222, and known-hosts has no host key"; do
  case=${c%%|*} want=${c#*|}
  new_job
  case $case in
    locked) args=(PRIVATE_KEY="$(cat "$t/locked")" KNOWN_HOSTS="$KNOWN") ;;
    none) args=(PRIVATE_KEY="not a key" KNOWN_HOSTS="$KNOWN") ;;
    hashed) args=(PRIVATE_KEY="$(cat "$t/general")" KNOWN_HOSTS="|1|c2FsdA==|aGFzaA== $hostkey") ;;
    badhosts) args=(PRIVATE_KEY="$(cat "$t/general")" KNOWN_HOSTS="github.com not-a-key") ;;
    nohosts) args=(PRIVATE_KEY="$(cat "$t/general")") ;;  # GitHub's API is unreachable here (port 9)
    unpinned) args=(PRIVATE_KEY="$(cat "$t/deploy_port")" KNOWN_HOSTS="github.com $hostkey") ;;
  esac
  if run auth/ssh/ssh.sh "${args[@]}"; then bad "$case: accepted"
  elif said "$want"; then ok "$case: refused ($(sed -n 's/^::error:://p' "$t/job/log" | head -1))"
  else bad "$case: failed without '$want': $(tail -2 "$t/job/log")"; fi
  remember_agent
done

echo "$checks checks, $n failed"
[[ $n == 0 ]] && echo "all auth/ssh checks passed"
[[ $n == 0 ]]
