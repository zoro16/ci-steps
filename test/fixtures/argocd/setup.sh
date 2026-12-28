#!/usr/bin/env bash
# Argo CD for testing deploy/argocd-wait: k3s, a git daemon serving a manifests repository (test/fixtures/argocd/app),
# Argo CD (API on http://127.0.0.1:18080), an account with only applications get, and an auto-synced app "demo".
# Writes MANIFESTS_URL and ARGOCD_TOKEN (masked) to $GITHUB_ENV.
set -euo pipefail
VERSION=v3.6.7 SHA256=d66136c93d0bb5af563e5dc784dfdf1276e13a2e2dbcd559454c84ebebcfbb04
f=$PWD/.ci-steps-fixtures/argocd
k() { docker exec -i ci-steps-argocd kubectl "$@"; }
api() { curl -fsS -H 'Content-Type: application/json' "$@"; }
# k3s sometimes exits during startup on GitHub runners: show why.
trap 'docker logs --tail 60 ci-steps-argocd 2>&1 | sed "s/^/k3s: /" >&2 || true' ERR

docker rm -f ci-steps-argocd ci-steps-argocd-git >/dev/null 2>&1 || true
rm -rf "$f" && mkdir -p "$f/w" && cp -R test/fixtures/argocd/app "$f/w/"
git -C "$f/w" init -q -b main && git -C "$f/w" add -A && git -C "$f/w" -c user.name=t -c user.email=t@example.test commit -qm init
git clone -q --bare "$f/w" "$f/git/manifests.git" && chmod -R a+rwX "$f/git"
docker run -d --name ci-steps-argocd-git -v "$f/git:/srv/git" \
  alpine:3.25.1@sha256:deacde40308b959536d03736c06b3d40e090189155a25fe244ec5c606cf9dc2e \
  sh -c 'apk add --no-cache -q git-daemon && git config --global --add safe.directory "*" &&
         exec git daemon --reuseaddr --base-path=/srv/git --export-all --enable=receive-pack /srv/git' >/dev/null
docker run -d --name ci-steps-argocd --privileged -p 127.0.0.1:18080:30080 \
  rancher/k3s:v1.37.3-k3s1@sha256:80bfd663457d6bab8f12c97a6023bd681ceca2a3e9de8279e995665a33a2b956 \
  server --disable=traefik,metrics-server,servicelb \
  --kubelet-arg=eviction-hard=nodefs.available\<200Mi,imagefs.available\<200Mi >/dev/null
curl -fsSL -o "$f/install.yaml" "https://raw.githubusercontent.com/argoproj/argo-cd/$VERSION/manifests/install.yaml"
echo "$SHA256  $f/install.yaml" | sha256sum -c - >/dev/null
# Argo CD's Redis comes from public.ecr.aws, which keeps refusing GitHub's shared runners ("429 Too Many Requests: Data
# limit exceeded"). Take the same image from Google's mirror of Docker Hub, by digest (the tag Argo CD names, 8.10.1-alpine,
# on Docker Hub, the mirror and ECR alike). An Argo CD VERSION that names another Redis fails here until REDIS follows it.
ecr_redis=public.ecr.aws/docker/library/redis:8.10.1-alpine
REDIS=mirror.gcr.io/library/redis@sha256:ef216d85ec44f4fdf7c0e6df2d1757a4734ed32fbb278cabd3181b5a27353b79
grep -q "image: $ecr_redis\$" "$f/install.yaml" || { echo "::error::Argo CD $VERSION does not run $ecr_redis: update REDIS in $0"; exit 1; }
sed "s|image: $ecr_redis\$|image: $REDIS|" "$f/install.yaml" >"$f/install-mirror.yaml"
if grep -n 'public\.ecr\.aws' "$f/install-mirror.yaml"; then echo "::error::images from public.ecr.aws left in Argo CD $VERSION"; exit 1; fi
for _ in $(seq 120); do k get --raw /readyz >/dev/null 2>&1 && break; sleep 1; done
ip=$(docker inspect ci-steps-argocd-git | jq -r '.[0].NetworkSettings.Networks[].IPAddress' | head -1)
url=git://$ip/manifests.git
for _ in $(seq 60); do git ls-remote "$url" >/dev/null 2>&1 && break; sleep 1; done

k create namespace argocd >/dev/null
k -n argocd apply --server-side -f - <"$f/install-mirror.yaml" >/dev/null
k -n argocd patch cm argocd-cmd-params-cm --type merge -p '{"data":{"server.insecure":"true"}}' >/dev/null
k -n argocd patch cm argocd-cm --type merge -p '{"data":{"accounts.ci":"apiKey"}}' >/dev/null
k -n argocd patch cm argocd-rbac-cm --type merge \
  -p '{"data":{"policy.csv":"p, role:ci-wait, applications, get, */*, allow\ng, ci, role:ci-wait\n"}}' >/dev/null
k -n argocd patch svc argocd-server -p '{"spec":{"type":"NodePort","ports":[{"name":"http","port":80,"targetPort":8080,"nodePort":30080}]}}' >/dev/null
k -n argocd rollout restart deploy/argocd-server >/dev/null
for d in argocd-server argocd-repo-server argocd-redis; do k -n argocd rollout status "deploy/$d" --timeout=300s >/dev/null; done
k -n argocd rollout status statefulset/argocd-application-controller --timeout=300s >/dev/null
for _ in $(seq 60); do curl -fsS -o /dev/null http://127.0.0.1:18080/api/version && break; sleep 2; done

pw=$(k -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d)
session=$(api http://127.0.0.1:18080/api/v1/session -d "$(jq -nc --arg p "$pw" '{username: "admin", password: $p}')" | jq -r .token)
token=$(api -H "Authorization: Bearer $session" -X POST http://127.0.0.1:18080/api/v1/account/ci/token -d '{}' | jq -r .token)
echo "::add-mask::$token"
jq -n --arg url "$url" '{apiVersion: "argoproj.io/v1alpha1", kind: "Application", metadata: {name: "demo", namespace: "argocd"},
  spec: {project: "default", source: {repoURL: $url, targetRevision: "main", path: "app"},
         destination: {server: "https://kubernetes.default.svc", namespace: "demo"},
         syncPolicy: {automated: {prune: true, selfHeal: true}, syncOptions: ["CreateNamespace=true"]}}}' | k apply -f - >/dev/null
{ echo "MANIFESTS_URL=$url"; echo "ARGOCD_TOKEN=$token"; } >>"$GITHUB_ENV"
echo "Argo CD $VERSION at http://127.0.0.1:18080, manifests at $url"
