# ci-steps

Reusable GitHub Actions **composite actions**, one per CI step. You choose which steps run and in what order. See [PLAN.md](PLAN.md) for the full roadmap.

> **Status: pre-release (0.x).** Every action except the cloud logins runs in this repo's self-test under [nektos/act](https://github.com/nektos/act), against real servers where it matters: OpenBao, Vault, OpenLDAP, an MIT KDC, Keycloak, k3s, a registry and a NuGet feed. Nothing has run on GitHub-hosted runners yet, so OIDC, CodeQL, SARIF upload, cosign signing, cloud logins (AWS/Azure/GCP, EKS/AKS/GKE) and real publishing (npm, crates.io, RubyGems, NuGet, GoReleaser) are untested end to end. `v1` gets tagged when GitHub CI is green and a real repo uses these actions. Until then, pin a commit SHA.

## Available

| Action | What it does |
|---|---|
| `auth/vault` | Log in to **HashiCorp Vault or OpenBao** (jwt/GitHub OIDC, approle, kubernetes, ldap, userpass, token) and export secrets as masked env vars |
| `auth/oidc-token` | Get the job's GitHub OIDC JWT for any audience (custom STS, IdP token exchange) |
| `auth/command` | Escape hatch: any command that prints `{"ENV": "value"}`, e.g. 1Password, Doppler, Infisical, your own script |
| `auth/cleanup` | Revoke tokens and blank exported vars. **Run last with `if: always()`** |
| `version` | GitVersion 7 → `semver`, `major-minor-patch`, `major`, `sha`, … |
| `vuln-scan/common` | Trivy (dependencies, licences, IaC misconfig) and gitleaks (secrets), SARIF to code scanning; vulnerabilities with no fix are listed, not failed. Linux runners |
| `release/github` | Tag and GitHub release for a version; re-runs skip an existing release |
| `auth/aws` · `auth/azure` · `auth/gcp` | Cloud login with GitHub OIDC (IAM role · Entra ID federated credential, which also exports `ARM_*` for Terraform · Workload Identity Federation) |
| `auth/gcp-ssh` | **IAP + OS Login SSH** as the Workload Identity service account: short-lived OS Login key, host keys pinned from guest attributes, ssh config with an IAP ProxyCommand (ssh, scp, Ansible by VM name; no public IP, no port 22, no stored key) |
| `auth/registry` | `docker login`: ECR/ACR/Artifact Registry use the cloud session, ghcr.io the job token, others username/password |
| `auth/oidc-exchange` | **SSO / IdP** token: RFC 8693 exchange of the GitHub OIDC JWT (or any token), or client credentials with a secret or the GitHub JWT as client assertion (Entra ID federation). Okta, Entra ID, Keycloak, Auth0, Dex, Authentik |
| `auth/ldap` | **OpenLDAP / AD** bind check over LDAPS or StartTLS (cleartext refused), then exports the bind credentials masked |
| `auth/kerberos` | **Active Directory / Kerberos**: `kinit` from a keytab, exports `KRB5CCNAME`/`KRB5_CONFIG` for GSSAPI clients |
| `auth/kubernetes` | kubeconfig from a secret, a server + token, or EKS/AKS/GKE via the cloud session; kept outside the workspace |
| `deploy/kubernetes` | Server-side `kubectl apply` (files or kustomize), then wait for every rollout |
| `deploy/gce` | Compute Engine VMs without SSH: set instance metadata; the ci-steps agent on the VM pulls the image, runs `docker compose up` and reports back through guest attributes |
| `cost/terraform` | Infracost on a pull request: monthly cost of base vs head from the HCL (no cloud credentials), one updated PR comment, optional `fail-above` |
| `deploy/manifests` | GitOps: set an image (tag + digest) in a Kustomize overlay or Helm values file of a manifests repo, then push or open a PR |
| `deploy/argocd-wait` | Wait until Argo CD has synced that commit and the app is Healthy on the digest (REST API, a get-only token); fails early on Degraded |
| `metrics/dora` | DORA metrics from the repository's GitHub deployments: deployment frequency, lead time, change failure rate, time to restore, per environment (`metrics.yml` runs it on a schedule) |
| `notify/webhook` | Post a run's outcome to **Slack** (and Mattermost), **Microsoft Teams**, **Google Chat**, **Discord** or any URL as JSON, via incoming webhooks; a failed post only warns |
| `static-analysis/codeql` | CodeQL for any language (ruby, rust, csharp, java-kotlin, python, …) |
| **Node.js** | |
| `setup/node` | Node (from `.nvmrc`/`.node-version` or LTS) and install via npm/pnpm/yarn, detected from the lockfile |
| `lint/node` · `unit-test/node` · `integration-test/node` | Run `lint` / `test` / `test:integration` scripts (or a `command`) |
| `static-analysis/node` | `typecheck` script (or `tsc --noEmit`) + CodeQL |
| `vuln-scan/node` | `npm`/`pnpm`/`yarn audit`, gated at `high` |
| `release/npm` | Set version, publish with trusted publishing (OIDC) or a token, provenance, `next` tag for pre-releases |
| **Go** | |
| `setup/go` | Go from `go.mod`, module and build cache |
| `lint/go` · `unit-test/go` · `integration-test/go` | gofmt + `go vet` · `go test -race` · `go test -tags=integration` |
| `static-analysis/go` · `vuln-scan/go` | staticcheck + CodeQL · govulncheck (reachable vulnerabilities only) |
| `release/goreleaser` | GoReleaser binaries and GitHub release (or a snapshot) |
| **Rust** | |
| `setup/rust` | Toolchain from `rust-toolchain(.toml)` (installs rustup if missing), clippy, rustfmt, cargo cache |
| `lint/rust` · `unit-test/rust` · `integration-test/rust` | `cargo fmt --check` + clippy `-D warnings` · lib/bin tests · `tests/` |
| `release/crate` | Set version, `cargo publish` with crates.io trusted publishing or a token |
| **Ruby** | |
| `setup/ruby` | Ruby from `.ruby-version`, cached bundle |
| `lint/ruby` · `unit-test/ruby` · `integration-test/ruby` | RuboCop · RSpec (`~integration` tag) or `rake test` · RSpec `integration` tag or `rake test:integration` |
| `release/gem` | Set `VERSION`, build, push with RubyGems trusted publishing or an API key |
| **C# / .NET** | |
| `setup/dotnet` | SDK from `global.json`, `restore --locked-mode` with a NuGet cache when lock files exist |
| `lint/dotnet` · `unit-test/dotnet` · `integration-test/dotnet` | `dotnet format --verify-no-changes` · `dotnet test` without / with `Category=Integration` |
| `vuln-scan/dotnet` | `dotnet list package --vulnerable`, transitive included, gated at `high` |
| `release/nuget` | `dotnet pack` with the version, push with nuget.org trusted publishing or an API key |
| **Terraform modules** | |
| `setup/terraform` | Terraform from `.terraform-version` (checksum-verified, tool-cached), `init -backend=false`, plugin cache |
| `lint/terraform` · `unit-test/terraform` · `integration-test/terraform` | `fmt -check` + `validate` · `terraform test` · `terraform test` on `tests/integration` |
| **React Native** | JS/TS steps: use the Node actions. Native builds and store releases aren't built yet (see PLAN.md §11) |
| **Docker** | |
| `setup/docker` | Buildx (+ QEMU for other architectures) |
| `build/docker` | Build once and load locally: the image the next four steps test |
| `lint/docker` | hadolint |
| `unit-test/docker` | container-structure-test |
| `integration-test/docker` | Compose up `--wait`, run a test command, always tear down |
| `static-analysis/docker` | dockle |
| `vuln-scan/docker` | Trivy image scan (a local image, or pulled from the registry), SARIF; licences of the application dependencies (not OS packages); vulnerabilities with no fix are listed, not failed |
| `release/docker` | Multi-arch push tagged `1.2.3`/`1.2`/`1`/`latest`/`sha-…`/`tree-…`, SBOM + provenance, cosign keyless signing |
| `release/docker-promote` | Release an image already pushed (found by its source tree) by adding version tags to the same digest; no rebuild. Rescans the digest first: fixable HIGH/CRITICAL CVEs stop the release |

Runner requirements: bash, curl and jq for every action, plus docker (with compose) for `vuln-scan/common`, `vuln-scan/docker` and the Docker steps. `auth/ldap` and `auth/kerberos` install `ldap-utils` / `krb5-user` with apt when missing. GitHub-hosted Ubuntu runners have the rest. Terraform IaC misconfiguration and Ruby/Rust dependency vulnerabilities are covered by `vuln-scan/common` (Trivy reads `Gemfile.lock` and `Cargo.lock`).

## Example

```yaml
permissions:
  contents: write
  id-token: write          # auth/vault jwt, auth/oidc-token
  security-events: write   # SARIF upload

jobs:
  ci:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v7
        with: { fetch-depth: 0 }    # GitVersion and gitleaks history need it

      - uses: zoro16/ci-steps/auth/vault@v1
        with:
          url: https://bao.example.com
          role: ci-my-repo            # jwt role bound to this repo's OIDC claims
          secrets: |
            secret/data/ci/my-repo  sonar_token | SONAR_TOKEN
            database/creds/ci       username    | DB_USER
            database/creds/ci       password    | DB_PASS

      - id: v
        uses: zoro16/ci-steps/version@v1
      - uses: zoro16/ci-steps/vuln-scan/common@v1
      # … lint / test steps in any order …
      - uses: zoro16/ci-steps/release/github@v1
        if: github.ref == 'refs/heads/main'
        with:
          version: ${{ steps.v.outputs.semver }}

      - uses: zoro16/ci-steps/auth/cleanup@v1
        if: always()
```

### Vault / OpenBao role for GitHub OIDC

```sh
bao auth enable jwt
bao write auth/jwt/config \
  oidc_discovery_url=https://token.actions.githubusercontent.com \
  bound_issuer=https://token.actions.githubusercontent.com
bao write auth/jwt/role/ci-my-repo role_type=jwt user_claim=repository \
  bound_audiences=https://github.com/your-org \
  bound_claims='{"repository":"your-org/my-repo"}' \
  token_policies=ci-my-repo token_ttl=15m
```

For deploy roles, bind `environment` too (`bound_claims='{"repository":"your-org/my-repo","environment":"prod"}'`). `vault` takes the same commands.

### Active Directory / OpenLDAP

Use the server's `ldap` auth method (`method: ldap`, `username`, `password`). Or, better, have the LDAP secrets engine issue rotated service-account credentials and read them through `secrets:`.

### Docker pipeline

```yaml
      - uses: zoro16/ci-steps/setup/docker@v1
        with: { platforms: linux/arm64 }
      - uses: zoro16/ci-steps/lint/docker@v1
      - id: img
        uses: zoro16/ci-steps/build/docker@v1
      - uses: zoro16/ci-steps/unit-test/docker@v1
        with: { image: '${{ steps.img.outputs.image }}' }
      - uses: zoro16/ci-steps/integration-test/docker@v1
        with: { image: '${{ steps.img.outputs.image }}', command: 'curl -fsS localhost:8080/health' }
      - uses: zoro16/ci-steps/static-analysis/docker@v1
        with: { image: '${{ steps.img.outputs.image }}' }
      - uses: zoro16/ci-steps/vuln-scan/docker@v1
        with: { image: '${{ steps.img.outputs.image }}' }
      - uses: zoro16/ci-steps/auth/registry@v1
        with: { registry: ghcr.io }
      - uses: zoro16/ci-steps/release/docker@v1   # needs packages write + id-token write (signing)
        with: { image: 'ghcr.io/${{ github.repository }}', version: '${{ steps.v.outputs.semver }}' }
```

## Golden-path workflows

For the usual order, call one reusable workflow per project instead of listing steps:

```yaml
jobs:
  ci:
    uses: zoro16/ci-steps/.github/workflows/node.yml@v1    # or go, rust, ruby, dotnet, terraform, docker
    permissions: {contents: write, id-token: write, actions: read, security-events: write}
    with:
      working-directory: packages/api
      release: ${{ github.ref == 'refs/heads/main' }}
      environment: release            # optional: required reviewers before publishing
    secrets:
      npm-token: ${{ secrets.NPM_TOKEN }}   # omit for trusted publishing
```

Each stage is its own job, chained with `needs:` so stages run in order and the first failure stops the rest:

```
version → lint → unit-test → integration-test → static-analysis → vuln-scan → package → release
```

- **Stage jobs** (`contents: read`; `security-events: write` only for the static-analysis and vuln-scan stages, which upload SARIF): each checks out, runs setup and its stage. They get no secrets and no OIDC token, so dependencies and build scripts can't reach publish credentials. `skip: lint, integration-test` (any of `lint`, `unit-test`, `integration-test`, `static-analysis`, `vuln-scan`; an unknown name fails the run) turns stages off; like `codeql: false`, a skipped stage shows as skipped and the chain carries on. Per language: `package` builds the release artifact (npm tarball, `.gem`, `.nupkg`, verified crate) and only runs with `release: true`; Go and Terraform have no `package` stage, Terraform has no `static-analysis` stage, and Docker adds `build` after `lint`, which saves the image as an artifact so every later stage tests that exact image.
- **`release`** (only with `release: true`, `contents: write` + `id-token: write`, optional `environment`): publishes the artifact the `package` stage built, without installing or building anything, then creates the tag and GitHub release. Exceptions: GoReleaser and Docker build inside the release job (Dockerfile `RUN` steps execute in BuildKit, not on the runner).

Trade-off: every stage job checks out and runs setup again (dependency installs come from cache), so a run uses more runner minutes than one job would.

Release jobs restore no caches, because the stage jobs run dependency code and could have poisoned them. `dry-run: true` runs the release job without publishing. A different order, extra services or cloud auth for integration tests means using the actions directly. The workflows reference this repo as `zoro16/ci-steps@v1` (a reusable workflow can't address its own repo any other way). A fork must replace that name everywhere, or its workflows keep running this repo's actions: `grep -rl zoro16/ci-steps . | xargs sed -i 's#zoro16/ci-steps#acme/ci-steps#g'`.

### CI, CD and release for an app shipped as an image

Every language has two modes; ready-to-copy callers live in [`examples/`](examples):

- **Package** (`examples/<language>/`): `ci.yml` on pull requests, `release.yml` on merges to production, which runs the stages again and publishes the package (npm, crates.io, RubyGems, NuGet, GoReleaser binaries, or a tag and GitHub release for Go and Terraform modules).
- **Image** (`examples/image/`): `ci.yml` (the language's stages, then the image's), `cd.yml` (push to ECR, deploy to dev and staging) and `release.yml` (promote to production). Set `language:` to the app's language, or `none` for a repository that is only a Dockerfile.

Copy `examples/GitVersion.yml` too, so the production branch gets plain versions. `ci.yml` runs under act once per language against the fixtures (`test/workflows/golden.yml`).

### Monorepos

Give each project its own GitVersion config and tag prefix (`examples/monorepo/`):

```yaml
# services/api/GitVersion.yml (GitVersion 7)
workflow: GitHubFlow/v1
calculation:
  tag-prefix: api/v                   # tags api/v1.2.0; other projects' tags don't count
  ignore:
    paths: ['^(?!/?services/api/)']   # commits that change nothing under services/api don't count
```

and pass `version-config: services/api/GitVersion.yml` and `tag-prefix: api/v` to the workflow (every golden workflow, `ci.yml`, `cd.yml`, `release.yml` and `promote.yml` take them), with `on: … paths: ['services/api/**']` so each project's pipeline runs only for its changes. A commit that touches only `services/web` leaves the API's version alone (the self-test checks exactly that). GoReleaser reads tags itself and isn't monorepo-aware.

### Build arguments and secrets

`docker.yml` (and `ci.yml`) take `build-args` and `build-secrets`. Build secrets are BuildKit secrets read from GCP Secret Manager, `id=projects/<project>/secrets/<name>[/versions/<v>]`, one per line; the Dockerfile reads them with `RUN --mount=type=secret,id=<id>` and they never land in an image layer. Only the release job reads them (it needs `gcp-workload-identity-provider`, and `gcp-service-account` with `secretmanager.secretAccessor`); pull-request builds get empty files, so stage jobs, which run untrusted code, never see a secret. For a frontend that bakes its env file into the bundle (Vite, CRA), build one image per environment.

### Compute Engine VMs without SSH

`deploy-gce.yml` (or the `deploy/gce` action after `auth/gcp`) deploys an image, pinned by digest, to a docker compose service on Compute Engine VMs:

1. GitHub OIDC → Workload Identity → a service account with `compute.instances.setMetadata` and `compute.instances.get` on the VMs (nothing else: no SSH key, no OS Login, no open port).
2. It sets instance metadata `ci-steps-deploy-<service>` = `{id, service, image}` on each VM.
3. The ci-steps agent on the VM (`deploy/gce/agent`, a systemd service) sees the change at once (metadata `wait_for_change`), refuses images not pinned by digest or outside its `ALLOWED_IMAGES` (registry host matched exactly, path on a `/` boundary) and services outside `SERVICES`, logs in to Artifact Registry as the VM's service account, pulls, writes `IMAGE_<SERVICE>=<image>` to the compose project's `.env`, runs `docker compose up -d <service>` and waits for the healthcheck (container logs stay in the VM journal, never in the report).
4. It reports `ok` or `failed: <reason>` in guest attribute `ci-steps/<service>`; the job waits for every VM and fails with the reason.

VM setup (once): docker with compose, `jq`, the compose file with `image: ${IMAGE_DEVELOPMENT:-…}` per service, `/etc/ci-steps/agent.env` (`examples/gce-vm/agent.env`), `examples/gce-vm/install-agent.sh`, metadata `enable-guest-attributes=TRUE`, and the VM's service account allowed to read the registry. Because the VM pulls and the agent only accepts your registry, someone who can write the metadata still can't run an arbitrary image. Tested against a mock of the metadata server and GCE API (`deploy-gce` in the self-test), not yet on a real VM.

### GCP: Workload Identity per environment, IAP SSH, Terraform cost

Two ways into GCP from a workflow, both keyless:

- **`auth/gcp`**: GitHub OIDC → Workload Identity → a service account (impersonation). Lock the provider to your organisation (`attribute_condition = "assertion.repository_owner_id == '<numeric id>'"`; the numeric id survives an org rename) and bind each service account to one repository **and GitHub Environment** (`principal://…/subject/repo:<org>/<repo>:environment:<env>`). Only jobs that run in that environment can impersonate it, so pull requests and other branches can't; protect the environment (required reviewers, deployment branches). Every ci-steps job that authenticates takes `environment` (`docker.yml`'s release job, `deploy-gce.yml`, `deploy.yml`).
- **`auth/gcp-ssh`** (after `auth/gcp`): SSH to VMs through **IAP with OS Login** as that service account. A fresh key is registered with OS Login for `ttl` and removed by `auth/cleanup`; host keys come from the VM's guest attributes. The service account needs `roles/iap.tunnelResourceAccessor` and `roles/compute.osAdminLogin` on the VMs it deploys to (not project-wide), `roles/compute.viewer`, and `roles/iam.serviceAccountUser` on each VM's own service account. `deploy-gce.yml` with `method: iap-ssh` and `compose-dir` deploys this way, with nothing installed on the VM; `method: agent` (below) needs `compute.instances.setMetadata` instead of SSH.

**Terraform cost**: `terraform-cost.yml` (a separate job next to `ci.yml`, because it needs `pull-requests: write`) runs Infracost on every pull request and keeps one comment with the monthly cost change per project (`examples/terraform/ci.yml`, `examples/terraform/infracost.yml` for one module priced per environment's tfvars). It reads only the HCL, with no cloud credentials; the Infracost API key (free) is used to look up prices. Without the key, as in pull requests from forks, the check is skipped with a notice. `fail-above: 100` fails the check when the monthly cost goes up by more than 100 USD.

### Notifications

Every workflow that releases or deploys (`<language>.yml` and `docker.yml` with `release: true`, `cd.yml`, `release.yml`) ends with a `notify` job that posts the outcome (✅ success, ❌ failure with the failed jobs, ⚪ cancelled) and a link to the run. Put the webhook URLs in one secret, one per line, and pass it as `notify-webhooks`:

```
https://hooks.slack.com/services/T000/B000/XXXX
https://prod-00.westeurope.logic.azure.com/workflows/…    # Teams: a Workflows "post to a channel when a webhook request is received" URL
https://chat.googleapis.com/v1/spaces/…/messages?key=…
slack=https://mattermost.example.com/hooks/xxx            # kind= picks the format when the host doesn't tell it
json=https://n8n.example.com/webhook/releases             # any other app: status, title, details, url, repository, ref, sha
```

The app is detected from the host; prefix `slack=`, `teams=`, `google-chat=`, `discord=` or `json=` otherwise (Mattermost and Rocket.Chat take Slack's format; Zapier, n8n, Power Automate flows or your own service take `json`). `notify-on: failure` posts only broken runs, `never` turns it off. Without the secret the job does nothing. `notify/webhook` also works as a step in your own workflows.

Three entry points, one per trigger. A Ruby app with a Dockerfile and a separate Kustomize manifests repository needs these three files:

```yaml
# .github/workflows/pr.yml: every pull request. The language's stages, then the image's (built and scanned, not pushed).
on: pull_request
jobs:
  ci:
    uses: zoro16/ci-steps/.github/workflows/ci.yml@v1
    permissions: {contents: write, packages: write, id-token: write, actions: read, security-events: write}
    with:
      language: ruby             # node | go | rust | ruby | dotnet | terraform | none
      docker: true
      skip: integration-test     # any of lint, unit-test, integration-test, static-analysis, vuln-scan
```

```yaml
# .github/workflows/main.yml: every merge to main. Image to ECR (signed), then dev, then staging.
on: {push: {branches: [main]}}
jobs:
  cd:
    uses: zoro16/ci-steps/.github/workflows/cd.yml@v1
    permissions: {contents: write, packages: write, id-token: write, actions: read, security-events: write}
    with:
      image: 123456789012.dkr.ecr.eu-west-1.amazonaws.com/api
      aws-region: eu-west-1
      push-aws-role: arn:aws:iam::123456789012:role/ecr-push
      manifests-repository: my-org/k8s-manifests
      image-name: api                       # the image name the base Deployment uses
      app-id: ${{ vars.MANIFESTS_APP_ID }}  # GitHub App with contents (+ pull requests) write on the manifests repo
      dev-overlay: apps/api/overlays/dev
      staging-overlay: apps/api/overlays/staging
      apply: true                           # false: Argo CD / Flux applies the commits
      dev-aws-role: arn:aws:iam::123456789012:role/deploy-dev
      dev-cluster: dev
      staging-aws-role: arn:aws:iam::123456789012:role/deploy-staging
      staging-cluster: staging
    secrets:
      app-private-key: ${{ secrets.MANIFESTS_APP_KEY }}   # or manifests-token: a fine-grained token
```

```yaml
# .github/workflows/production.yml: every merge to production. Promote the image staging ran, release, deploy.
on: {push: {branches: [production]}}
jobs:
  release:
    uses: zoro16/ci-steps/.github/workflows/release.yml@v1
    permissions: {contents: write, packages: write, id-token: write}
    with:
      image: 123456789012.dkr.ecr.eu-west-1.amazonaws.com/api
      aws-region: eu-west-1
      promote-aws-role: arn:aws:iam::123456789012:role/ecr-promote
      manifests-repository: my-org/k8s-manifests
      image-name: api
      app-id: ${{ vars.MANIFESTS_APP_ID }}
      production-overlay: apps/api/overlays/production   # opened as a pull request in the manifests repo
    secrets:
      app-private-key: ${{ secrets.MANIFESTS_APP_KEY }}
```

The `permissions` are the most any job inside asks for (GitHub checks that before running); the stage jobs themselves only get `contents: read` (plus `security-events: write` for SARIF), and secrets only reach the jobs that push, deploy or release. Each deploy runs in a GitHub Environment (`dev`, `staging`, `production`; renamable with `*-environment`): add required reviewers there to gate staging or production, and trust that environment in each AWS role. `ci.yml`, `cd.yml` and `release.yml` are built from `<language>.yml`, `docker.yml`, `deploy.yml` and `promote.yml`, which you can also call yourself for a different shape.

How the pieces fit:
- **Overlays pin the digest.** `deploy/manifests` sets `images: [{name: api, newName: <ECR repo>, newTag: <version>, digest: sha256:…}]` in the overlay's `kustomization.yaml`; kustomize then runs `<repo>@<digest>`, so a moved tag can't change what runs. Dev and staging are pushed to the manifests repo (retrying if another deploy pushed first); production is a pull request.
- **Helm charts** (an Argo CD / Flux app with per-environment values files): point the overlay at the values file (`dev-overlay: apps/api/values-dev.yaml`) and set `image-name` to the image map's key (`image`, or `api.image` in an umbrella chart). `deploy/manifests` sets `repository`, `tag` and, if the chart has one, `digest`; otherwise the digest goes into the tag (`1.4.0@sha256:…`), which a `repository:tag` template renders as a pinned reference. `apply: true` needs a Kustomize overlay; Helm values are rendered by Argo CD / Flux.
- **Production runs the image staging ran.** CD tags every image `tree-<git tree hash>`. On `production`, `promote.yml` looks up the image for its own source tree and adds the release tags (`1.4.0`, `1.4`, `1`, `latest`) to that digest without rebuilding. Merge commits, squash merges and fast-forwards all keep the tree of `main`; a fix committed only on `production` doesn't, and the release fails rather than ship an image nobody tested (build it on `main` first). Before tagging, it checks the image's cosign signature: it must come from a workflow run of this repository on `main` (CD signs by default) and name this same source tree, so someone who can only push to the registry can neither plant a `tree-*` image nor point the tag at an older signed one.
- **Registries with immutable tags** (Artifact Registry immutable tags, ECR `IMMUTABLE`): set `immutable-tags: true` on `cd.yml` and `release.yml` (or `docker.yml` / `promote.yml`). The moving tags `1.2`, `1` and `latest` are skipped; the exact version, `sha-*` and `tree-*` still work, so promotion is unchanged. If a tree was built before (a revert back to earlier content), its `tree-*` tag stays on the first image and production promotes that one. A re-run of an image job that already pushed fails, because its version tag exists: re-run only the failed jobs.
- **Licences** are checked by default (`vuln-scanners: vuln,misconfig,license` on `ci.yml`, `cd.yml` and the language workflows) and fail at the same severities as vulnerabilities: Trivy rates forbidden licences (AGPL and the like) CRITICAL and restricted ones (GPL, LGPL) HIGH. The source scan reads them from lockfiles that record them (npm's) and installed packages; Go, Rust, Ruby and Python lockfiles don't, so for those the image scan is the check. The image scan covers application dependencies only: OS packages (GPL coreutils) would flag every distro image. To allow one, list its name (`LGPL-2.1-only`) in `.trivyignore` in the project directory (the Docker build context for the image); to turn the check off, drop `license` from `vuln-scanners`.
- **Versions** come from GitVersion on each branch. Give the production branch a stable label in your `GitVersion.yml` (`calculation: {branches: {production: {regex: ^production$, label: '', increment: Patch, mode: ContinuousDeployment}}}`, GitVersion 7's layout; see `examples/GitVersion.yml`), or releases are tagged as pre-releases.
- **Wait for Argo CD** (`argocd-server`, `dev-argocd-application`, `staging-argocd-application`, secret `argocd-token`): after pushing, each deploy job polls Argo CD's API until the app has synced this commit (or a later one) and is Synced and Healthy on the new digest, so staging only starts once dev runs, and the notification reports the rollout, not just the commit. It fails early when the app turns Degraded on this deploy, or the sync of this commit fails, and at once on a bad token. The token needs only `applications, get` (an Argo CD account with `apiKey`, policy `p, role:ci, applications, get, */*, allow`), and the runner must reach the API server: a self-hosted runner, or the API exposed with TLS. Production in `release.yml` is a pull request by default and can't be waited on; with `production-mode: push`, set `production-argocd-application`. Flux isn't covered.
- **Vulnerabilities after the build.** CD scans each image once, and new CVEs keep being published. `release.yml` scans the exact digest again before tagging it (`scan: true`): fixable HIGH/CRITICAL ones stop the release. `rescan.yml` (see `examples/image/rescan.yml`) scans the latest release's image on a schedule and posts to chat when it finds fixable ones. Every scan also lists the HIGH/CRITICAL vulnerabilities that have **no fix**: they don't fail anything (`ignore-unfixed`), but they appear as a warning and in the run summary, per package with Trivy's status. `will_not_fix` or `end_of_life` there means no fix is coming: replace the package or the base image. CVEs accepted in `.trivyignore` are listed too (`--show-suppressed`).
- **Metrics.** Every unit-test action writes a summary table on the run page: tests passed, failed and skipped (parsed from the runner's own summary: go test, cargo test, RSpec / Minitest, dotnet test, terraform test, node --test, Jest, Vitest) and line coverage when the run leaves a report (Go always; Istanbul `coverage-summary.json`, `lcov.info`, SimpleCov or Cobertura from your own test setup). `metrics.yml` (see `examples/image/metrics.yml`) reports DORA metrics from the deployments GitHub records for each `environment:` job. In pull-request mode a production "deployment" is the PR being opened, and a failure is a failed deploy run, not an incident.
- **Apply from the workflow** (`apply: true`) assumes the environment's AWS role, writes a kubeconfig for the EKS cluster and `kubectl apply`s the overlay (server-side), waiting for rollouts. It isn't available with `mode: pr`; there Argo CD / Flux applies on merge, or a workflow in the manifests repository runs `auth/aws` → `auth/kubernetes` (`method: eks`) → `deploy/kubernetes` on push.

## Conventions

`test/conventions.sh` enforces the mechanical rules in CI, and `test/pins.sh` checks that every pinned SHA really is the tag its comment names. These rules are fixed for `v1`: once it is tagged, breaking one means `v2`.

- **One action per step**, at `<stage>/<language>` (or `auth/<provider>`, `version`, `vuln-scan/common`, `release/<target>`). Each is a composite action named `ci-steps/<path>`, with a description.
- **Names are kebab-case**, for inputs and outputs alike.
- **Every input has a description.** Required inputs have no default; optional ones have an explicit default.
- **Booleans are the strings `'true'` and `'false'`.** List inputs are plural and newline-separated (`files`, `configs`, `secrets`, `build-args`). `platforms` is comma-separated, following Docker.
- **Shared input names:**
  - `working-directory`: the project directory, default `.`.
  - `version`: the SemVer to release, from `version`'s `semver` output.
  - `image`: the image under test, from `build/docker`'s `image` output.
  - `fail-on`: the gate threshold, using the tool's own levels.
  - `upload-sarif`: send scanner results to code scanning; scanners also output the SARIF path.
  - `token`: a registry or API token.
- **Two kinds of stage steps.** Steps that run your project's own commands take `command`, which replaces the default (Node also takes `script`, a `package.json` script name). Steps that wrap a tool take that tool's config instead (`configs`, `compose-file`, `ignore`, …).
- **Secrets never go into outputs.** They are masked env vars, and `auth/cleanup` blanks them.
- **No `${{ }}` inside `run:`.** Values reach scripts through `env:`, which prevents script injection.
- **Golden-path workflows call this repo's actions as `zoro16/ci-steps/<path>@v1`.** The conventions check verifies that the path exists, that only declared inputs are passed and that required ones are set.
- **Everything is pinned.** Third-party actions use full commit SHAs and container images use digests. Downloaded binaries are checksum-verified on every run.

## Notes

- Secrets go to env vars only. Composite actions can't declare dynamic outputs, and outputs that contain secrets don't cross jobs.
- `auth/vault` reads each path once, so a dynamic engine (database, ldap, aws) gives a matching username/password pair.
- Set `CI_STEPS_CACHE` to a persistent directory (for example on self-hosted runners) to keep the Trivy DB, tool binaries, rustup and apt downloads between runs. Unset, they go to `RUNNER_TEMP` (rustup: its usual home).
- **Release actions share the job with the build.** `npm publish`, `cargo publish`, `gem build` and `dotnet pack` run project code (lifecycle scripts, `build.rs`, proc-macros, MSBuild targets) in the same job that holds the publish credential or `id-token: write`. `release/crate` hides the token and the runner vars from its build, but nothing in one job is isolated from the rest of it. When build-time dependencies aren't trusted, build and test in a job with no `id-token: write` and no secrets, then publish from a separate job with no build step.
- Release actions rewrite the version in the checkout (`package.json`, `Cargo.toml`, `version.rb`) and don't commit it: the tag is the source of truth.
- Env names like `PATH`, `LD_*`, `GITHUB_*` and `NODE_OPTIONS` are refused.

## Development

```sh
bao server -dev -dev-root-token-id=root &         # or: vault server -dev
VAULT_ADDR=http://127.0.0.1:8200 ROOT_TOKEN=root test/auth.sh
```

Run the whole self-test locally as GitHub Actions with [nektos/act](https://github.com/nektos/act):

```sh
test/act.sh                # every job; or: test/act.sh go kubernetes
ACT=/path/to/act test/act.sh   # if act is not on PATH
```

The golden-path workflows' `zoro16/ci-steps/...@v1` actions are served from a snapshot of your working tree (tagged `v1` in a throwaway repo under `~/.cache/ci-steps`). Fixture files that a release step rewrites are restored after each job, and files you had already changed are left alone.

Everything is downloaded once and reused: action repos (act offline mode), the Trivy DB, tool binaries and the .NET SDK (in `~/.cache/ci-steps`), Node and GitVersion (act's `act-toolcache` volume), and the npm and buildx caches (act's cache server). Logs go to `~/.cache/ci-steps/logs/`. Under act, OIDC, CodeQL and SARIF upload don't exist; the workflow skips those checks there.

CI (`.github/workflows/self-test.yml`) runs:
- actionlint, shellcheck, the conventions check and the pin check;
- the auth tests against OpenBao **and** Vault;
- `auth/ldap` against OpenLDAP (LDAPS, StartTLS, and the refusals for a wrong password, cleartext and an untrusted CA), `auth/kerberos` against an MIT KDC, and `auth/oidc-exchange` against Keycloak (client credentials, then a real RFC 8693 exchange);
- `auth/kubernetes` and `deploy/kubernetes` against k3s (kubeconfig and service-account token logins, a rollout, RBAC scoping, cleanup);
- GitVersion, and vuln-scan against generated bad fixtures (the gates must fail);
- `release/github` against a stub `gh`;
- the full stage set for every language on a fixture project. Publishing runs as a dry run, except NuGet (a real push to a folder feed) and Docker (a real push to a throwaway registry, then a digest check on every tag);
- every golden-path workflow end to end, with the release job as a dry run (Docker: stage jobs only, since its release is covered above). The subdirectory secret-history scan must find a leak that was committed and later deleted;
- under act only, `test/workflows/golden.yml`: `ci.yml` once per language, as the callers in `examples/` use it. GitHub resolves `ci.yml`'s nested `@v1` calls while parsing any workflow that calls it, so these can't sit in `.github/workflows` until a `v1` tag exists (the conventions check enforces that);
- on GitHub only, CodeQL for node, go, ruby, rust and csharp.

`self-release.yml` (manual) releases this repo with its own actions and moves the major tag.
