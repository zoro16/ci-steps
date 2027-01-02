#!/usr/bin/env bash
# Write a private kubeconfig for METHOD, export KUBECONFIG, check the connection.
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/common.sh"
# shellcheck source=lib/auth.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/auth.sh"

command -v kubectl >/dev/null || install_kubectl "$KUBECTL_VERSION"

kc="$(state_dir)/kubeconfig"
umask 077
case $METHOD in
  kubeconfig)
    [[ -n $KUBECONFIG_CONTENT ]] || die "method kubeconfig needs the kubeconfig input"
    printf '%s\n' "$KUBECONFIG_CONTENT" >"$kc"
    # Mask the credential values, parsed properly (quoted, block or flow YAML alike), not every line:
    # masking lines would hide words like 'apiVersion' everywhere in the log.
    creds=$(kubectl config view --raw -o json --kubeconfig "$kc") || die "kubeconfig input does not parse"
    while IFS= read -r v; do mask "$v"; done < <(jq -r '.users[]?.user // {} | (.token, .password,
      ."client-key-data", ."client-certificate-data", (."auth-provider".config // {} | .[]),
      (.exec.env // [] | .[].value)) | select(type == "string" and . != "")' <<<"$creds")
    ;;
  token)
    [[ -n $SERVER && -n $TOKEN ]] || die "method token needs server and token"
    mask "$TOKEN"
    # Written here, not with kubectl config set-credentials --token: other users can read a program's arguments.
    ca=''
    if [[ -n $CA ]]; then
      [[ $CA == *'-----BEGIN CERTIFICATE-----'* ]] || die "ca must be a PEM certificate"
      ca=$(printf '%s\n' "$CA" | base64 | tr -d '\n')
    fi
    printf '%s' "$TOKEN" | jq -sR --arg server "$SERVER" --arg ca "$ca" '{
      apiVersion: "v1", kind: "Config", "current-context": "ci",
      clusters: [{name: "ci", cluster: ({server: $server} + (if $ca == "" then {} else {"certificate-authority-data": $ca} end))}],
      users: [{name: "ci", user: {token: .}}],
      contexts: [{name: "ci", context: {cluster: "ci", user: "ci"}}]}' >"$kc"
    ;;
  eks)
    [[ -n $CLUSTER && -n $REGION ]] || die "method eks needs cluster and region"
    aws eks update-kubeconfig --name "$CLUSTER" --region "$REGION" --kubeconfig "$kc" >/dev/null
    ;;
  aks)
    [[ -n $CLUSTER && -n $RESOURCE_GROUP ]] || die "method aks needs cluster and resource-group"
    az aks get-credentials --name "$CLUSTER" --resource-group "$RESOURCE_GROUP" --file "$kc" --overwrite-existing --only-show-errors
    # Entra ID clusters: use the az login session instead of the interactive device-code flow.
    # kubectl runs kubelogin for them, also in later steps, and GitHub's images don't have it.
    if grep -q 'command: *"\{0,1\}kubelogin' "$kc"; then
      command -v kubelogin >/dev/null || tool_install kubelogin
      KUBECONFIG=$kc kubelogin convert-kubeconfig -l azurecli
    fi
    ;;
  gke)
    # The cluster's endpoint and CA from the GKE API, and an access token from auth/gcp's credentials (lib/auth.sh).
    [[ -n $CLUSTER && -n $REGION ]] || die "method gke needs cluster and region"
    project=${PROJECT:-${CLOUDSDK_CORE_PROJECT:-${GCLOUD_PROJECT:-}}}
    [[ -n $project ]] || die "method gke needs project, or auth/gcp with project-id"
    gcp_access_token "${GOOGLE_APPLICATION_CREDENTIALS:-}"
    gke_cluster "$project" "$REGION" "$CLUSTER"
    name="gke_${project}_${REGION}_${CLUSTER}"
    # The token comes in on stdin, so it is never on a command line. It lasts about an hour.
    printf '%s' "$GCP_ACCESS_TOKEN" | jq -sR --arg name "$name" --arg server "https://$GKE_ENDPOINT" --arg ca "$GKE_CA" '{
      apiVersion: "v1", kind: "Config", "current-context": $name,
      clusters: [{name: $name, cluster: ({server: $server} + (if $ca == "" then {} else {"certificate-authority-data": $ca} end))}],
      users: [{name: $name, user: {token: .}}],
      contexts: [{name: $name, context: {cluster: $name, user: $name}}]}' >"$kc"
    ;;
  *) die "method must be kubeconfig, token, eks, aks or gke" ;;
esac

export KUBECONFIG=$kc
[[ -n $NAMESPACE ]] && kubectl config set-context --current --namespace="$NAMESPACE" >/dev/null
echo "KUBECONFIG=$kc" >>"$GITHUB_ENV"
echo KUBECONFIG >>"$(state_dir)/exported"
ctx=$(kubectl config current-context)
echo "context=$ctx" >>"$GITHUB_OUTPUT"
kubectl version -o json >/dev/null 2>&1 || { kubectl version; die "cannot reach the cluster with context '$ctx'"; }
echo "Connected: context $ctx, server $(kubectl config view --minify -o jsonpath='{.clusters[0].cluster.server}')"
