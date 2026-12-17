#!/usr/bin/env bash
# Write a private kubeconfig for METHOD, export KUBECONFIG, check the connection.
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/common.sh"

if ! command -v kubectl >/dev/null; then
  case $(arch) in
    amd64) sum=1926169e7cc6b4db41157ea544fb523ef2bf610602d2685839e5628fea9c6cdd ;;
    arm64) sum=221b7e17e75568a6b65f8c73e8c2db5392784c0083328b83e9c80e603817eee0 ;;
  esac
  [[ $KUBECTL_VERSION == v1.38.0 ]] || sum=$(curl -fsSL "https://dl.k8s.io/release/$KUBECTL_VERSION/bin/linux/$(arch)/kubectl.sha256")
  bin="$(cache_dir bin)/kubectl-$KUBECTL_VERSION"
  fetch "https://dl.k8s.io/release/$KUBECTL_VERSION/bin/linux/$(arch)/kubectl" "$sum" "$bin"
  bindir="$(state_dir)/bin"
  chmod +x "$bin" && mkdir -p "$bindir" && ln -sf "$bin" "$bindir/kubectl"
  export PATH="$bindir:$PATH" && echo "$bindir" >>"$GITHUB_PATH"
fi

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
    export KUBECONFIG=$kc
    args=(--server="$SERVER")
    if [[ -n $CA ]]; then printf '%s\n' "$CA" >"$kc.ca"; args+=(--certificate-authority="$kc.ca" --embed-certs); fi
    kubectl config set-cluster ci "${args[@]}" >/dev/null
    kubectl config set-credentials ci --token="$TOKEN" >/dev/null
    kubectl config set-context ci --cluster=ci --user=ci >/dev/null
    kubectl config use-context ci >/dev/null
    rm -f "$kc.ca"
    ;;
  eks)
    [[ -n $CLUSTER && -n $REGION ]] || die "method eks needs cluster and region"
    aws eks update-kubeconfig --name "$CLUSTER" --region "$REGION" --kubeconfig "$kc" >/dev/null
    ;;
  aks)
    [[ -n $CLUSTER && -n $RESOURCE_GROUP ]] || die "method aks needs cluster and resource-group"
    az aks get-credentials --name "$CLUSTER" --resource-group "$RESOURCE_GROUP" --file "$kc" --overwrite-existing --only-show-errors
    # Entra ID clusters: use the az login session instead of the interactive device-code flow.
    if command -v kubelogin >/dev/null; then KUBECONFIG=$kc kubelogin convert-kubeconfig -l azurecli; fi
    ;;
  gke)
    # get-gke-credentials wrote it into the workspace; move it out so nothing can commit or upload it.
    [[ -f ${KUBECONFIG:-} ]] || die "get-gke-credentials produced no kubeconfig"
    mv "$KUBECONFIG" "$kc"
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
