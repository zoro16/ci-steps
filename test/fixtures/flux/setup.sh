#!/usr/bin/env bash
# Flux for testing deploy/flux-wait: k3s (API on https://127.0.0.1:16443), a git server with the manifests repository
# (git:// for deploy/manifests to push to, smart HTTP for Flux, which takes no git://), and Flux. In the repository:
# app/ (test/fixtures/argocd/app), applied by the Kustomization "demo"; and from test/fixtures/flux/repo, clusters/,
# applied by "apps", which applies the Kustomization "demo-helm" (helm/), which applies the HelmRelease demo-helm/web
# of chart/. Writes MANIFESTS_URL, KUBECONFIG (a service account with what deploy/flux-wait needs, reconcile
# included) and NOBODY_KUBECONFIG (one with no access at all) to $GITHUB_ENV.
set -euo pipefail
VERSION=v2.10.2 SHA256=428a968ef6b2bcb3c2b9b99ec03add8cf2384374c2df3fedb2e8c32e3c8fc374
f=$PWD/.ci-steps-fixtures/flux
k() { docker exec -i ci-steps-flux kubectl "$@"; }
# k3s sometimes exits during startup on GitHub runners: show why.
trap 'docker logs --tail 60 ci-steps-flux 2>&1 | sed "s/^/k3s: /" >&2; docker logs --tail 20 ci-steps-flux-git 2>&1 | sed "s/^/git: /" >&2' ERR

docker rm -f ci-steps-flux ci-steps-flux-git >/dev/null 2>&1 || true
rm -rf "$f" && mkdir -p "$f/w" && cp -R test/fixtures/argocd/app "$f/w/" && cp -R test/fixtures/flux/repo/. "$f/w/"
git -C "$f/w" init -q -b main && git -C "$f/w" add -A && git -C "$f/w" -c user.name=t -c user.email=t@example.test commit -qm init
git clone -q --bare "$f/w" "$f/git/manifests.git" && chmod -R a+rwX "$f/git"
cat >"$f/lighttpd.conf" <<'EOF'
server.document-root = "/srv/git"
server.port = 8080
server.modules = ("mod_alias", "mod_cgi", "mod_setenv")
alias.url = ("/git" => "/usr/libexec/git-core/git-http-backend")
$HTTP["url"] =~ "^/git" {
  cgi.assign = ("" => "")
  setenv.add-environment = ("GIT_PROJECT_ROOT" => "/srv/git", "GIT_HTTP_EXPORT_ALL" => "")
}
EOF
docker run -d --name ci-steps-flux-git -v "$f/git:/srv/git" -v "$f/lighttpd.conf:/etc/lighttpd/flux.conf:ro" \
  alpine:3.25.1@sha256:deacde40308b959536d03736c06b3d40e090189155a25fe244ec5c606cf9dc2e \
  sh -c 'apk add --no-cache -q git-daemon lighttpd && git config --system --add safe.directory "*" || exit 1
         git daemon --reuseaddr --base-path=/srv/git --export-all --enable=receive-pack /srv/git &
         exec lighttpd -D -f /etc/lighttpd/flux.conf' >/dev/null
docker run -d --name ci-steps-flux --privileged -p 127.0.0.1:16443:6443 \
  rancher/k3s:v1.37.3-k3s1@sha256:80bfd663457d6bab8f12c97a6023bd681ceca2a3e9de8279e995665a33a2b956 \
  server --disable=traefik,metrics-server,servicelb --tls-san=127.0.0.1 \
  --kubelet-arg=eviction-hard=nodefs.available\<200Mi,imagefs.available\<200Mi >/dev/null
curl -fsSL -o "$f/install.yaml" "https://github.com/fluxcd/flux2/releases/download/$VERSION/install.yaml"
echo "$SHA256  $f/install.yaml" | sha256sum -c - >/dev/null
for _ in $(seq 120); do k get --raw /readyz >/dev/null 2>&1 && break; sleep 1; done
ip=$(docker inspect ci-steps-flux-git | jq -r '.[0] | select(.State.Running) | .NetworkSettings.Networks[].IPAddress' | head -1)
[[ -n $ip ]] || { echo "::error::the git server container exited"; false; }
url=git://$ip/manifests.git http_url=http://$ip:8080/git/manifests.git
for _ in $(seq 60); do git ls-remote "$url" >/dev/null 2>&1 && git ls-remote "$http_url" >/dev/null 2>&1 && break; sleep 1; done
git ls-remote "$http_url" >/dev/null

k apply --server-side -f - <"$f/install.yaml" >/dev/null
# The image and artifact controllers take no part and would only pull images.
k -n flux-system delete deployment image-reflector-controller image-automation-controller source-watcher --ignore-not-found >/dev/null
for d in source-controller kustomize-controller helm-controller; do k -n flux-system rollout status "deploy/$d" --timeout=300s >/dev/null; done
k create namespace demo >/dev/null
# The GitRepository polls every 30 s and the Kustomization every 10 minutes: without reconcile, a deploy reaches the
# Kustomization when the source fetches it, which is what a wait without reconcile relies on.
k apply -f - >/dev/null <<EOF
apiVersion: source.toolkit.fluxcd.io/v1
kind: GitRepository
metadata: {name: manifests, namespace: flux-system}
spec: {interval: 30s, url: "$http_url", ref: {branch: main}}
---
apiVersion: kustomize.toolkit.fluxcd.io/v1
kind: Kustomization
metadata: {name: demo, namespace: flux-system}
spec: {interval: 10m, sourceRef: {kind: GitRepository, name: manifests}, path: ./app, prune: true, timeout: 2m}
---
apiVersion: kustomize.toolkit.fluxcd.io/v1
kind: Kustomization
metadata: {name: apps, namespace: flux-system}
spec: {interval: 10m, sourceRef: {kind: GitRepository, name: manifests}, path: ./clusters, prune: true, timeout: 2m}
EOF
k -n flux-system wait --for=condition=Ready kustomization/demo kustomization/apps --timeout=180s >/dev/null
# apps creates demo-helm, which creates the HelmRelease: wait for each to exist before waiting for it to be Ready.
for o in "flux-system kustomization/demo-helm" "demo-helm helmrelease/web"; do
  read -r ns obj <<<"$o"
  for _ in $(seq 60); do k -n "$ns" get "$obj" >/dev/null 2>&1 && break; sleep 2; done
  k -n "$ns" wait --for=condition=Ready "$obj" --timeout=240s >/dev/null
done

# What deploy/flux-wait needs (README), reconcile included, for one service account; nothing for another.
k apply -f - >/dev/null <<'EOF'
apiVersion: v1
kind: ServiceAccount
metadata: {name: flux-wait, namespace: flux-system}
---
apiVersion: v1
kind: ServiceAccount
metadata: {name: nobody, namespace: flux-system}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata: {name: flux-wait}
rules:
  - {apiGroups: [kustomize.toolkit.fluxcd.io], resources: [kustomizations], verbs: [get, patch]}
  - {apiGroups: [helm.toolkit.fluxcd.io], resources: [helmreleases], verbs: [get, patch]}
  - {apiGroups: [source.toolkit.fluxcd.io], resources: [gitrepositories, ocirepositories, buckets], verbs: [get, patch]}
  - {apiGroups: [apps], resources: [deployments, statefulsets, daemonsets], verbs: [get, list]}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata: {name: flux-wait}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: flux-wait}
subjects: [{kind: ServiceAccount, name: flux-wait, namespace: flux-system}]
EOF
ca=$(k config view --raw -o jsonpath='{.clusters[0].cluster.certificate-authority-data}')
for sa in flux-wait nobody; do
  token=$(k -n flux-system create token "$sa" --duration=2h)
  echo "::add-mask::$token"
  jq -n --arg ca "$ca" --arg token "$token" '{apiVersion: "v1", kind: "Config", "current-context": "k3s",
    clusters: [{name: "k3s", cluster: {server: "https://127.0.0.1:16443", "certificate-authority-data": $ca}}],
    users: [{name: "sa", user: {token: $token}}], contexts: [{name: "k3s", context: {cluster: "k3s", user: "sa"}}]}' >"$f/kubeconfig-$sa"
  chmod 600 "$f/kubeconfig-$sa"
done
{ echo "MANIFESTS_URL=$url"; echo "KUBECONFIG=$f/kubeconfig-flux-wait"; echo "NOBODY_KUBECONFIG=$f/kubeconfig-nobody"; } >>"$GITHUB_ENV"
echo "Flux $VERSION, Kustomizations flux-system/demo and flux-system/apps (> demo-helm > HelmRelease demo-helm/web) from $http_url (pushes to $url)"
