#!/usr/bin/env bash
# Install the ci-steps deploy agent on a Compute Engine VM (Debian/Ubuntu with docker + compose). Run as root on the VM,
# from a checkout of ci-steps, after writing /etc/ci-steps/agent.env (see agent.env next to this file).
# Then, from a workstation: gcloud compute instances add-metadata VM --zone ZONE --metadata enable-guest-attributes=TRUE
set -euo pipefail
cd "$(dirname "$0")/../.."
command -v jq >/dev/null || apt-get install -y jq
[[ -f /etc/ci-steps/agent.env ]] || { echo "write /etc/ci-steps/agent.env first" >&2; exit 1; }
install -m 755 deploy/gce/agent/ci-steps-agent /usr/local/bin/ci-steps-agent
install -m 644 deploy/gce/agent/ci-steps-agent.service /etc/systemd/system/ci-steps-agent.service
systemctl daemon-reload
systemctl enable --now ci-steps-agent
systemctl --no-pager status ci-steps-agent | head -5
