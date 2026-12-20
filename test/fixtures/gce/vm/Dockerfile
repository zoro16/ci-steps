# Stand-in for a Compute Engine VM: sshd on 2222 (host network), an OS Login-style user with passwordless sudo, docker
# (the host's, through its socket) and the agent's tools. The gcloud stub in the self-test plays OS Login and IAP.
# sshd runs as that user (non-root): it can then log in only as itself, which is all the test needs.
FROM alpine:3.25.1@sha256:deacde40308b959536d03736c06b3d40e090189155a25fe244ec5c606cf9dc2e
RUN apk add --no-cache openssh-server bash curl jq sudo docker-cli docker-cli-compose \
 && adduser -D -s /bin/bash sa_1234 && passwd -u sa_1234 \
 && echo 'sa_1234 ALL=(ALL) NOPASSWD: ALL' >/etc/sudoers.d/sa_1234 \
 && ssh-keygen -A && chown sa_1234 /etc/ssh/ssh_host_* \
 && { printf '%s\n' 'Port 2222' 'PasswordAuthentication no' 'AuthorizedKeysFile /keys/authorized_keys' 'StrictModes no' \
        'PidFile /tmp/sshd.pid'; cat /etc/ssh/sshd_config; } >/tmp/c && mv /tmp/c /etc/ssh/sshd_config  # first value wins
USER sa_1234
CMD ["/usr/sbin/sshd", "-D", "-e"]
