#!/usr/bin/env bash
# az login as an app registration with this job's OIDC token as its federated credential (lib/auth.sh), in a
# private AZURE_CONFIG_DIR, and ARM_* for Terraform's azurerm provider. auth/cleanup logs out and removes it.
# Env: CLIENT_ID, TENANT_ID, SUBSCRIPTION_ID, ALLOW_NO_SUBSCRIPTIONS.
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/common.sh"
# shellcheck source=lib/auth.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/auth.sh"

guid='^[0-9A-Fa-f]{8}-([0-9A-Fa-f]{4}-){3}[0-9A-Fa-f]{12}$'
for v in CLIENT_ID TENANT_ID SUBSCRIPTION_ID; do
  [[ -z ${!v:-} || ${!v} =~ $guid ]] || die "$v must be a GUID, got '${!v}'"
done
[[ -n ${CLIENT_ID:-} && -n ${TENANT_ID:-} ]] || die "client-id and tenant-id are required"
allow=${ALLOW_NO_SUBSCRIPTIONS:-false}
[[ $allow =~ ^(true|false)$ ]] || die "allow-no-subscriptions must be true or false, got '$allow'"
[[ -n ${SUBSCRIPTION_ID:-} || $allow == true ]] || die "set subscription-id, or allow-no-subscriptions: true"
# The login session (refreshable tokens) stays in this job's private state dir, not the runner user's ~/.azure.
AZURE_CONFIG_DIR="$(state_dir)/azure-cli"
mkdir -p "$AZURE_CONFIG_DIR" && chmod 700 "$AZURE_CONFIG_DIR"
export AZURE_CONFIG_DIR
touch "$(state_dir)/azure"  # auth/cleanup: az logout
azure_login "$CLIENT_ID" "$TENANT_ID" "${SUBSCRIPTION_ID:-}" "$allow"
export_var AZURE_CONFIG_DIR "$AZURE_CONFIG_DIR"
export_var ARM_CLIENT_ID "$CLIENT_ID"
export_var ARM_TENANT_ID "$TENANT_ID"
export_var ARM_SUBSCRIPTION_ID "${SUBSCRIPTION_ID:-}"
export_var ARM_USE_OIDC true
echo "Logged in to Azure as $CLIENT_ID${SUBSCRIPTION_ID:+ (subscription $SUBSCRIPTION_ID)}"
