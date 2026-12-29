#!/bin/sh
# A git server over ssh for the self-test's auth-ssh job, run in an Alpine container on the host network: sshd on
# 127.0.0.1:$PORT, user git, repositories acme/lib and acme/app with one commit each. Each line of
# /keys/authorized_keys has a forced command that serves one repository (see only below), as a forge's deploy key
# does. /tmp/ready appears once sshd is about to start.
set -eu
: "${PORT:?}"
apk add --no-cache openssh-server git >/dev/null
adduser -D -h /srv/git -s /bin/sh git && passwd -u git >/dev/null 2>&1
mkdir -p /srv/git/acme
for r in lib app; do
  w=/tmp/work-$r
  git init -q -b main "$w" && echo "$r" >"$w/README"
  git -C "$w" add README && git -C "$w" -c user.name=ci -c user.email=ci@example.invalid commit -qm "$r"
  git clone -q --bare "$w" "/srv/git/acme/$r.git"
done
# scp-style URLs ask for acme/lib.git (relative to the home directory), ssh:// ones for /acme/lib.git.
ln -s /srv/git/acme /acme
chown -R git /srv/git
cat >/usr/local/bin/only <<'EOF'
#!/bin/sh
# only OWNER/REPO: let this key read OWNER/REPO and nothing else.
case $SSH_ORIGINAL_COMMAND in
  "git-upload-pack '$1.git'" | "git-upload-pack '/$1.git'") exec git-upload-pack "/srv/git/$1.git" ;;
esac
echo "this key may read $1 only, not: $SSH_ORIGINAL_COMMAND" >&2
exit 1
EOF
chmod 755 /usr/local/bin/only
ssh-keygen -q -t ed25519 -N '' -f /etc/ssh/ssh_host_ed25519_key
printf '%s\n' "Port $PORT" 'ListenAddress 127.0.0.1' 'HostKey /etc/ssh/ssh_host_ed25519_key' 'PasswordAuthentication no' \
  'KbdInteractiveAuthentication no' 'PermitRootLogin no' 'AuthorizedKeysFile /keys/authorized_keys' 'StrictModes no' \
  'PidFile /run/sshd-ci.pid' 'LogLevel VERBOSE' >/etc/ssh/ci.conf
touch /tmp/ready
exec /usr/sbin/sshd -D -e -f /etc/ssh/ci.conf
