#!/usr/bin/env bash
# Workload Identity Federation for gcloud, the client libraries and Terraform: write the credentials file into the
# job's private state dir (not the workspace, so no artifact or docker build context can pick it up), check that
# Google accepts it, and export where it is. auth/cleanup removes it.
# Env: PROVIDER, SERVICE_ACCOUNT, PROJECT_ID.
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/common.sh"
# shellcheck source=lib/auth.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/auth.sh"

file="$(state_dir)/gcp-credentials.json"
gcp_credentials_file "${PROVIDER:-}" "${SERVICE_ACCOUNT:-}" "$file"
# Fail here, with the claims Google saw, rather than in the first gcloud command.
gcp_access_token "$file"
GCP_ACCESS_TOKEN=''
for v in GOOGLE_APPLICATION_CREDENTIALS CLOUDSDK_AUTH_CREDENTIAL_FILE_OVERRIDE GOOGLE_GHA_CREDS_PATH; do export_var "$v" "$file"; done
# The project: the input, else the service account's (name@<project>.iam.gserviceaccount.com).
project=${PROJECT_ID:-}
if [[ -z $project && ${SERVICE_ACCOUNT:-} =~ @([a-z][a-z0-9-]+)\.iam\.gserviceaccount\.com$ ]]; then project=${BASH_REMATCH[1]}; fi
if [[ -n $project ]]; then
  for v in CLOUDSDK_CORE_PROJECT CLOUDSDK_PROJECT GCLOUD_PROJECT GCP_PROJECT GOOGLE_CLOUD_PROJECT; do export_var "$v" "$project"; done
fi
echo "Authenticated to Google Cloud through $PROVIDER${SERVICE_ACCOUNT:+ as $SERVICE_ACCOUNT}${project:+ (project $project)}"
