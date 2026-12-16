#!/usr/bin/env bash
# docker login to a container registry. Cloud registries use the session from auth/aws, auth/azure or auth/gcp;
# explicit username/password always win.
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/common.sh"
host=${REGISTRY:?registry is required}
host=${host#*://}
host=${host%%/*}
user=${USERNAME:-} pass=${PASSWORD:-}

if [[ -z $pass ]]; then
  case $host in
    *.dkr.ecr.*.amazonaws.com)
      user=AWS; pass=$(aws ecr get-login-password --region "$(cut -d. -f4 <<<"$host")") ;;
    public.ecr.aws)
      user=AWS; pass=$(aws ecr-public get-login-password --region us-east-1) ;;
    *.azurecr.io)
      user=00000000-0000-0000-0000-000000000000
      pass=$(az acr login --name "${host%%.*}" --expose-token --output tsv --query accessToken) ;;
    *-docker.pkg.dev|gcr.io|*.gcr.io)
      user=oauth2accesstoken; pass=$(gcloud auth print-access-token) ;;
    ghcr.io)
      user=${user:-${GITHUB_ACTOR:?}}; pass=${GH_TOKEN:?} ;;
    *)
      die "no credentials for $host: set username and password (pass a secret)" ;;
  esac
fi
[[ -n $pass ]] || die "could not get a password for $host"
mask "$pass"
printf '%s' "$pass" | docker login "$host" --username "${user:?username is required for $host}" --password-stdin
echo "$host" >>"$(state_dir)/docker-registries"
