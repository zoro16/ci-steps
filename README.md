# ci-steps

Reusable GitHub Actions **composite actions**, one per CI step (they run on Forgejo Actions too, see [Forgejo](#forgejo)). You choose which steps run and in what order. See [PLAN.md](PLAN.md) for the full roadmap.

> **Status: released as `v1`** (`v1.0.0` to `v1.14.0`; `v1` follows the newest). Names, inputs and outputs are fixed for `v1`: `test/compat.sh` fails CI on any breaking change against the last release, and `self-release.yml` moves `v1` only to a commit whose self-test run passed. Pin `@v1`, or a commit SHA with its version as a comment (`@<sha> # v1.6.0`) and let Dependabot or Renovate bump it.
>
> **What has been tested where:**
> - **The self-test, on GitHub-hosted runners and under [nektos/act](https://github.com/nektos/act):** every action except the cloud logins, against real servers where it matters: OpenBao, Vault, OpenLDAP, an MIT KDC, Keycloak, k3s, Argo CD, Flux, a registry and a NuGet feed.
> - **Live on GitHub, in private test repositories (2026-12-30):** `ci.yml` and the release workflow of every language, a monorepo, and every action called from outside as `zoro16/ci-steps/<action>`. Real publishing to GitHub Packages (npm, RubyGems, NuGet) and a real GoReleaser release; the other registries as dry runs.
>   - **Images:** `cd.yml` to dev and staging (ghcr.io, cosign keyless signing with GitHub OIDC, overlays pushed to a manifests repository), an older run refused after a newer deploy, `release.yml` (the same digest promoted, a GitHub release, the production pull request), `metrics.yml` and `rescan.yml`.
>   - **Mobile:** a React Native app built for Android and iOS, the Android build signed, and `mobile-release.yml` refusing a tag CD didn't build. iOS unit tests on a native app, and the Android emulator.
>   - **Terraform stacks:** up to the AWS login, and the approval check refusing a merged pull request nobody approved.
> - **Locally:** the Android actions (SDK, Gradle build with the CI version, signing, lint, unit tests) on a fixture app.
> - **Against local stubs:** the store uploads (Google Play, AppGallery, App Store Connect) and Forgejo's release API. The stubs check request bodies and JWT signatures.
> - **Not verified, for lack of an account:** the cloud logins past the provider's refusal (AWS, Azure, GCP) and everything behind them (EKS, AKS, GKE, `deploy-gce.yml`, `deploy/container`, a Terraform apply, the sandbox clean-up with `aws-reaper`), Oracle Cloud (`auth/oci`), npmjs.com, crates.io, rubygems.org and nuget.org, store uploads, Infracost, and iOS signing.
> - **Not verified yet:** an approval by a second person that lets a Terraform apply through, the GitHub App token, real chat webhooks, and any Forgejo instance.

## Available

| Action | What it does |
|---|---|
| `auth/vault` | Log in to **HashiCorp Vault or OpenBao** (jwt/GitHub OIDC, approle, kubernetes, ldap, userpass, TLS client certificate, token) and export secrets as masked env vars |
| `auth/oidc-token` | Get the job's GitHub OIDC JWT for any audience (custom STS, IdP token exchange) |
| `auth/command` | Escape hatch: any command that prints `{"ENV": "value"}`, e.g. 1Password, Doppler, Infisical, your own script |
| `auth/cleanup` | Revoke tokens and blank exported vars. **Run last with `if: always()`** |
| `version` | GitVersion 7 → `semver`, `major-minor-patch`, `major`, `sha`, … |
| `version/tag` | The version of a pushed release tag (`v1.4.0` → `1.4.0`), refused unless the tag is `<tag-prefix><semver>` on a commit of `main` |
| `vuln-scan/common` | Trivy (dependencies, licences, IaC misconfig) and gitleaks (secrets), SARIF to code scanning; vulnerabilities with no fix are listed, not failed. Linux runners |
| `release/github` | Tag and release for a version with assets: GitHub (gh), or Forgejo / Gitea through their API; a re-run skips an existing release, one of another commit fails |
| `lint/workflows` | Checks the repository's own CI: actionlint and zizmor (script injection, unpinned or impostor actions, excessive permissions, persisted credentials) over `.github/workflows`, `.forgejo/workflows` and every `action.yml`. `ci.yml` runs it (`workflow-lint`) |
| `auth/aws` · `auth/azure` · `auth/gcp` | Cloud login with GitHub OIDC (IAM role · Entra ID federated credential, which also exports `ARM_*` for Terraform · Workload Identity Federation), exchanged by ci-steps' own scripts (`lib/auth.sh`) |
| `auth/gcp-ssh` | **IAP + OS Login SSH** as the Workload Identity service account: short-lived OS Login key, host keys pinned from guest attributes, ssh config with an IAP ProxyCommand (ssh, scp, Ansible by VM name; no public IP, no port 22, no stored key) |
| `auth/dependencies` | What a job needs to install **private dependencies**: SSH keys (through `auth/ssh`), variables with registry tokens, and files the repository doesn't hold. The standard pipelines run it before each `setup/<language>` ([how](#private-dependencies)) |
| `auth/ssh` | **SSH keys** (deploy keys or a user key) in an ssh-agent for private git dependencies or an ssh deploy, with the host keys pinned: GitHub's from its API, or yours. A deploy key named after its repository serves that repository only, so several work side by side |
| `auth/oci` | **Oracle Cloud** for the OCI CLI, SDKs and Terraform: the job's GitHub OIDC token exchanged at an IAM identity domain for a one-hour session token (UPST) bound to a key made for the job, or an API signing key |
| `auth/registry` | `docker login`: ECR/ACR/Artifact Registry use the cloud session, ghcr.io the job token, others username/password |
| `auth/oidc-exchange` | **SSO / IdP** token: RFC 8693 exchange of the GitHub OIDC JWT (or any token), or client credentials with a secret or the GitHub JWT as client assertion (Entra ID federation, with `github-audience: api://AzureADTokenExchange`). Okta, Entra ID, Auth0, Authentik; Dex with `extra-fields: connector_id=<connector>`. Keycloak exchanges its own tokens; GitHub's only with its older, disabled-by-default exchange and `extra-fields: subject_issuer=<alias>` |
| `auth/ldap` | **OpenLDAP / AD** bind check over LDAPS or StartTLS (cleartext refused), then exports the bind credentials masked |
| `auth/kerberos` | **Active Directory / Kerberos**: `kinit` from a keytab, exports `KRB5CCNAME`/`KRB5_CONFIG` for GSSAPI clients |
| `auth/kubernetes` | kubeconfig from a secret, a server + token, or EKS/AKS/GKE via the cloud session; kept outside the workspace. AKS with Entra ID: installs `kubelogin` where it is missing |
| `deploy/kubernetes` | Server-side `kubectl apply` (files or kustomize), then wait for every rollout |
| `deploy/gce` | Compute Engine VMs without SSH: set instance metadata; the ci-steps agent on the VM pulls the image, runs `docker compose up` and reports back through guest attributes |
| `deploy/container` | An image, pinned by digest, to **ECS** (a new revision of the service's task definition), **Cloud Run** or **Azure Container Apps** (a new revision), then wait until it runs with all the traffic; fails early with the platform's reason (circuit breaker rollback, revision not ready, activation failed) |
| `cost/terraform` | Infracost on a pull request: monthly cost of base vs head from the HCL (no cloud credentials), one updated PR comment, optional `fail-above` |
| `deploy/manifests` | GitOps: set an image (tag + digest) in a Kustomize overlay or Helm values file of a manifests repo, then push or open a PR; `refuse-older` keeps a newer version from being replaced by an older one |
| `deploy/argocd-wait` | Wait until Argo CD has synced that commit and the app is Healthy on the digest (REST API, a get-only token); fails early on Degraded |
| `deploy/flux-wait` | Wait until Flux has applied that commit and its workloads have rolled out on the digest (kubectl, get-only RBAC); fails early when Flux can't build or apply it, a HelmRelease rolls back, or a rollout passes its deadline |
| `deploy/terraform-targets` | What a run of a Terraform stacks repository does, from the event (plan, apply, drift) and for which targets, through the repository's driver script; refuses the same role for plan and apply |
| `deploy/terraform` | Plan, drift-check or apply one target: plans with a read-only plan role, applies with a different apply role and only the reviewed plan, checks that a pull request can't get the apply role, one plan comment per target ([Terraform stacks](#terraform-stacks)) |
| `metrics/dora` | DORA metrics from the repository's GitHub deployments: deployment frequency, lead time, change failure rate, time to restore, per environment (`metrics.yml` runs it on a schedule) |
| `notify/webhook` | Post a run's outcome to **Slack** (and Mattermost), **Microsoft Teams**, **Google Chat**, **Discord** or any URL as JSON, via incoming webhooks; a failed post only warns |
| `static-analysis/codeql` | CodeQL for any language (ruby, rust, csharp, java-kotlin, python, …) |
| **Node.js** | |
| `setup/node` | Node (from `.nvmrc`/`.node-version` or LTS) and install via npm/pnpm/yarn, detected from the lockfile |
| `lint/node` · `unit-test/node` · `integration-test/node` | Run `lint` / `test` / `test:integration` scripts (or a `command`) |
| `static-analysis/node` | `typecheck` script (or `tsc`: `--noEmit`, or `--build` when `tsconfig.json` has `references`) + CodeQL |
| `vuln-scan/node` | `npm`/`pnpm`/`yarn audit`, gated at `high` |
| `release/npm` | Set version, publish with trusted publishing (OIDC) or a token, `next` tag for pre-releases. A package keeps its visibility unless you set `access`; provenance for public packages of public repositories |
| **Go** | |
| `setup/go` | Go from `go.mod`, module and build cache |
| `lint/go` · `unit-test/go` · `integration-test/go` | gofmt + `go vet` · `go test -race` · `go test -tags=integration` |
| `static-analysis/go` · `vuln-scan/go` | staticcheck + CodeQL · govulncheck (reachable vulnerabilities only) |
| `release/goreleaser` | GoReleaser binaries and GitHub release (or a snapshot) |
| **Rust** | |
| `setup/rust` | Toolchain from `rust-toolchain(.toml)` (installs rustup if missing), clippy, rustfmt, cargo cache (keyed on the toolchain, `Cargo.lock` and the `CARGO*`/`RUST*` env) |
| `lint/rust` · `unit-test/rust` · `integration-test/rust` | `cargo fmt --check` + clippy `-D warnings` · lib/bin tests · `tests/` |
| `release/crate` | Set version, `cargo publish` with crates.io trusted publishing or a token |
| **Ruby** | |
| `setup/ruby` | Ruby from `.ruby-version`, cached bundle |
| `lint/ruby` · `unit-test/ruby` · `integration-test/ruby` | RuboCop · RSpec (`~integration` tag) or `rake test` · RSpec `integration` tag or `rake test:integration` |
| `release/gem` | Set `VERSION`, build, push with RubyGems trusted publishing or an API key |
| **C# / .NET** | |
| `setup/dotnet` | SDK from `global.json` or `dotnet-version` (several for tests on older frameworks), `restore --locked-mode` with a NuGet cache when lock files exist |
| `lint/dotnet` · `unit-test/dotnet` · `integration-test/dotnet` | `dotnet format --verify-no-changes` · `dotnet test` without / with `Category=Integration` |
| `vuln-scan/dotnet` | `dotnet list package --vulnerable`, transitive included, gated at `high` |
| `release/nuget` | `dotnet pack` with the version, push with nuget.org trusted publishing or an API key |
| **Terraform modules** | |
| `setup/terraform` | Terraform from `.terraform-version` (checksum-verified, tool-cached), `init -backend=false`, plugin cache |
| `lint/terraform` · `unit-test/terraform` · `integration-test/terraform` | `fmt -check` + `validate` · `terraform test` · `terraform test` on `tests/integration` |
| `integration-test/aws-reaper` | Sweep a sandbox AWS account clean of what integration tests leaked, with aws-nuke (pinned, checksum checked): a dry run unless `dry-run: false`, only the named account and never one in the blocklist; keeps the role it runs as, the GitHub OIDC provider, and what is tagged to keep |
| **Mobile apps** | React Native, Expo, Capacitor (Ionic), Cordova or native: the framework is detected (`framework: auto`). JS/TS steps are the Node actions; the standard pipeline is [`mobile.yml`](#mobile-apps) |
| `setup/android` | JDK (Temurin 17) and the Android SDK: the runner's, or the command-line tools (checksum-verified, metrics off); Gradle cache |
| `lint/android` · `unit-test/android` | Android Lint with a SARIF report · JVM unit tests (`test<Variant>UnitTest`) with counts in the summary |
| `integration-test/android` | Boot a headless emulator (KVM on Linux) and run end-to-end tests against it (Detox, Maestro, `connectedAndroidTest`); always stopped. Run on GitHub |
| `version/build-number` | The store build number (versionCode, CFBundleVersion): commit count on main + offset. On a release it finds the main commit with the same tree, so production gets the number CD gave that build, and stops if CD built another version |
| `build/android` | Expo prebuild / `cap sync` / `cordova prepare`, then the AAB and/or APK with versionName = X.Y.Z and versionCode = build number, set by a Gradle init script (no project file changes) and checked in the output |
| `sign/android` | Sign AABs (jarsigner) and APKs (zipalign for 16 KB pages, apksigner v2/v3) with the upload key, replacing the debug signature; checks the certificate fingerprint. Meant for a job with no checkout |
| `release/google-play` | Upload to a track with a service account (Edits API), staged rollout, release notes, mapping file; or move a versionCode Play already has to another track. A re-run finds its own upload |
| `release/appgallery` | **Huawei AppGallery Connect**: upload the AAB/APK to the draft, wait for processing, optionally submit for review |
| `setup/ios` · `unit-test/ios` | Xcode version and CocoaPods (from the Gemfile) · XCTest on the newest iPhone simulator |
| `build/ios` | Archive and export the IPA with CFBundleShortVersionString = X.Y.Z and the build number; manual signing (a temporary keychain, deleted afterwards), automatic (App Store Connect key), or an unsigned simulator build for pull requests. Signing and export haven't run with a real certificate yet |
| `release/app-store` | App Store Connect API key (no Apple ID): `upload` the IPA to TestFlight from Linux or macOS (Build Uploads API) and add tester groups; `submit` sends the uploaded build of a version for review |
| **Docker** | |
| `setup/docker` | Buildx with a builder of its own on a pinned BuildKit (+ QEMU, pinned, for other architectures) |
| `build/docker` | Build once and load locally: the image the next four steps test |
| `lint/docker` | hadolint |
| `unit-test/docker` | container-structure-test |
| `integration-test/docker` | Compose up `--wait`, run a test command (`$COMPOSE exec -T api …` runs in the stack), always tear down |
| `static-analysis/docker` | dockle |
| `vuln-scan/docker` | Trivy image scan (a local image, or pulled from the registry), SARIF; licences of the application dependencies (not OS packages); vulnerabilities with no fix are listed, not failed |
| `release/docker` | Multi-arch push tagged `1.2.3`/`1.2`/`1`/`latest`/`sha-…`/`tree-…`, SBOM + provenance, cosign keyless signing |
| `release/docker-promote` | Release an image already pushed (found by its source tree) by adding version tags to the same digest; no rebuild. Rescans the digest first: fixable HIGH/CRITICAL CVEs stop the release |

Runner requirements: bash 3.2 or later and curl for every action (jq too; when it's missing, as in Forgejo's default image, jq 1.8.2 is downloaded and checksum-verified), plus docker (with compose) for `vuln-scan/common`, `vuln-scan/docker` and the Docker steps. `auth/ldap` and `auth/kerberos` install `ldap-utils` / `krb5-user` with apt when missing. GitHub-hosted Ubuntu runners have the rest. macOS's own bash 3.2 works, and so do Alpine and other BusyBox images after `apk add bash curl jq` (with `libstdc++` for `version`'s GitVersion; `setup/rust` needs glibc, since rustup has no musl build). Terraform IaC misconfiguration and Ruby/Rust dependency vulnerabilities are covered by `vuln-scan/common` (Trivy reads `Gemfile.lock` and `Cargo.lock`).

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
        if: github.ref == 'refs/heads/main'   # or on a release tag: see "Releases"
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
bao write auth/jwt/role/ci-my-repo - <<'JSON'
{"role_type": "jwt", "user_claim": "repository", "bound_audiences": ["https://github.com/your-org"],
 "bound_claims": {"repository": "your-org/my-repo"}, "token_policies": ["ci-my-repo"], "token_ttl": "15m"}
JSON
```

`bound_claims` is what ties the role to your repository: any workflow on GitHub can ask for a token with your audience. For deploy roles, bind the environment too (`"bound_claims": {"repository": "your-org/my-repo", "environment": "prod"}`) and [limit that environment](#who-can-release). `vault` takes the same commands. The role is JSON because neither command line takes a map like `bound_claims` as `key=value`.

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

## Standard pipelines

For the usual order, call one reusable workflow per project instead of listing steps (for Terraform root modules applied per environment, see [Terraform stacks](#terraform-stacks)):

```yaml
jobs:
  ci:
    uses: zoro16/ci-steps/.github/workflows/node.yml@v1    # or go, rust, ruby, dotnet, terraform (docker.yml also needs image, and packages: write)
    permissions: {contents: write, id-token: write, actions: read, security-events: write}
    with:
      working-directory: packages/api
      release: ${{ github.ref_type == 'tag' }}   # on: {pull_request: {}, push: {tags: ['v*']}}: a release is a tag on main
      environment: release            # limit it to the tags v*, and keep the token in it (see "Who can release")
    secrets:
      npm-token: ${{ secrets.NPM_TOKEN }}   # omit for trusted publishing
```

Each stage is its own job, chained with `needs:` so stages run in order and the first failure stops the rest:

```
version → lint → unit-test → integration-test → static-analysis → vuln-scan → package → release
```

- **Stage jobs** (`contents: read`; `security-events: write` only for the static-analysis and vuln-scan stages, which upload SARIF): each checks out, runs setup and its stage. They get no OIDC token, and no secret but those that read [private dependencies](#private-dependencies), so dependencies and build scripts can't reach publish credentials. `skip: lint, integration-test` (any of `lint`, `unit-test`, `integration-test`, `static-analysis`, `vuln-scan`; an unknown name fails the run) turns stages off; like `codeql: false`, a skipped stage shows as skipped and the chain carries on. Per language: `package` builds the release artifact (npm tarball, `.gem`, `.nupkg`, verified crate) and only runs with `release: true`; Go and Terraform have no `package` stage, Terraform has no `static-analysis` stage, and Docker adds `build` after `lint`, which saves the image as an artifact so every later stage tests that exact image.
- **`release`** (only with `release: true`, `contents: write` + `id-token: write`, optional `environment`): publishes the artifact the `package` stage built, without installing or building anything, then creates the tag and GitHub release. Exceptions: GoReleaser and Docker build inside the release job (Dockerfile `RUN` steps execute in BuildKit, not on the runner).

Trade-off: every stage job checks out and runs setup again (installs come from a cache with npm, Go, Cargo, Bundler and Gradle, and with NuGet when there are lock files; pnpm and yarn install from the registry each time), so a run uses more runner minutes than one job would.

Release jobs restore no caches, because the stage jobs run dependency code and could have poisoned them. `dry-run: true` runs the release job without publishing. A different order, extra services or cloud auth for integration tests means using the actions directly. The pipelines call this repo's actions, and each other, as `$/<path>`: this repository at the commit the pipeline itself runs from. So `node.yml@<sha>` runs that commit throughout, and `node.yml@v1` runs what `v1` points at.
- **Self-hosted runners** need version 2.336.0 (July 2026) or newer. Runners that update themselves have it.
- **GitHub Enterprise Server** doesn't have `$/`, so the standard pipelines run on github.com and ghe.com only. The actions work there as before.
- **A release that stopped halfway can be run again.** A package that is in the registry already, with the same contents, is no error; one with other contents is. A tag that GoReleaser left without a release is removed.
- **A tag on a commit with its own workflow files:** the job's token may not create a tag on a commit whose files in `.github/workflows` differ from those on every branch (GitHub answers 403). That happens when a release job runs long after `main` moved on. Push the tag yourself and run the job again.
- **A fork** runs its own actions without changes. One thing names this repo: `release.yml` accepts images signed by `zoro16/ci-steps`' `docker.yml`, so a fork's callers set `certificate-identity-regexp`.

### Trusted publishing

Without a token the release jobs publish with GitHub's OIDC token. Each registry has to be told which workflow file may do that, and they don't agree on what the file of a called workflow is:

| Registry | Workflow file to enter for `<language>.yml@v1` called from your `release.yml` |
|---|---|
| npm | `release.yml`, of your repository |
| crates.io | `release.yml`, of your repository |
| RubyGems | `ruby.yml`, with *Workflow Repository Owner* `zoro16` and *Workflow Repository Name* `ci-steps` |
| nuget.org | none works: it [accepts only a file of the package's own repository](https://github.com/NuGet/NuGetGallery/issues/11000). Use an API key, or the job below |

Set `environment` and enter it with the registry too; without one, any branch's `release.yml` may publish ([why](#who-can-release)). crates.io adds a trusted publisher only to a crate that exists, so publish its first version with a token; npm too, but there the first version can be [staged](#tokens-that-stop-working). RubyGems' own trusted publishing needs no `trusted-publisher-role`: leave it empty, and the API key too. (That input is for an OIDC API key role, `rg_oidc_akr_…`.)

[npm](https://docs.npmjs.com/trusted-publishers) asks for three more things:
- **Allow `npm publish`** under *Allowed actions*. A new configuration allows only `npm stage publish`, which waits for a person.
- **Release within two days.** A configuration that hasn't published by then expires: delete it and make a new one.
- **`repository.url` in `package.json`** must be this GitHub repository exactly, letter case included.

For nuget.org without a stored key, let `dotnet.yml` test (without `release`) and publish in a job of your own, with `release.yml` as the policy's workflow file:

```yaml
jobs:
  test:
    uses: zoro16/ci-steps/.github/workflows/dotnet.yml@v1
    permissions: {contents: write, id-token: write, actions: read, security-events: write}
  publish:
    needs: test
    runs-on: ubuntu-latest
    permissions: {contents: write, id-token: write}
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
        with: {fetch-depth: 0, persist-credentials: false}
      - id: tag
        uses: zoro16/ci-steps/version/tag@v1
      - uses: zoro16/ci-steps/setup/dotnet@v1
        with: {cache: 'false'}
      - uses: zoro16/ci-steps/release/nuget@v1
        with: {version: '${{ steps.tag.outputs.semver }}', user: my-nuget-profile}
      - uses: zoro16/ci-steps/release/github@v1
        with: {version: '${{ steps.tag.outputs.semver }}'}
```

#### Tokens that stop working

- **npmjs.com:** npm [plans to end direct publishing with a token on 2027-02-28](https://github.blog/changelog/2026-12-14-npm-ending-bypass-2fa-direct-publishing-feb-28-2027-whats-next-ga), and every token that can do it expires that day. Two ways go on: trusted publishing (no token), or [staged publishing](https://docs.npmjs.com/staged-publishing): `staged: true` on `node.yml`, with a new stage-only token as `npm-token`. Staging uploads the version, and a maintainer approves it on npmjs.com with two-factor login; until then nobody can install it. It can also create a package, so a first version no longer needs a token that publishes. `release/npm` warns when it publishes to npmjs.com with a token. GitHub Packages and private registries aren't affected.
- **nuget.org:** an API key [lasts 30 days at most](https://devblogs.microsoft.com/dotnet/strengthening-nuget-supply-chain-security-reducing-api-key-lifetime/). `dotnet.yml` can only publish there with such a key, so renew the secret before each release, or publish from a job of your own as above.
- **Scope:** give every registry token the one package it is for (npm granular tokens, NuGet's glob pattern, crates.io's crate scope, RubyGems' gem scope). The release job compares the package's name with the repository's own before publishing, because the package comes from a job that ran dependencies; a narrow token is the second lock.

Private packages: GitHub Packages takes a token that may write packages (a classic personal access token with `write:packages`), not the release job's own. Pass it as the language's secret, with `registry` (node), `gem-host` (ruby), `nuget-source` (dotnet). The first version of a scoped npm package from a private repository also needs `access`, `restricted` or `public`. Rust has no GitHub registry; `registry-index` names a private one.

**npm packages that are built** (TypeScript, a bundle): build in the script `prepack`. The `package` job packs with `npm pack`, which runs `prepack` and `prepare` but not `prepublishOnly`; when a file that `package.json` names (`main`, `module`, `types`, `bin`, `exports`) is missing from the package and there is a `prepublishOnly`, the release stops instead of publishing without the build output.

### Who can release

Everyone who can push a branch can run a workflow on it, with any content: their own `release.yml`, `environment: production`, `id-token: write`. ci-steps' checks are part of the workflow, so that person can leave them out. What they can't change is GitHub's settings, so the limits have to be there:

1. **Limit every environment** that a cloud role, a trusted publisher or a secret depends on (*Settings → Environments → Deployment branches and tags*; private repositories need Pro or Team). GitHub allows every branch by default, and a workflow that names an environment that doesn't exist creates it without limits.

   | Environment | Allow |
   |---|---|
   | `dev`, `staging`, `image-environment` of `cd.yml` | branch `main` |
   | `production`, `release` | tags `v*` (`api/v*` in a monorepo) |
   | `stores` (mobile) | branch `main` and tags `v*` |
2. **Protect the tags** with a ruleset on `refs/tags/v*` (*Settings → Rules*), so that only release managers create them. An environment that allows `v*` is as open as those tags are.
3. **Keep publishing secrets in the environment,** not in the repository: `NPM_TOKEN`, `MANIFESTS_APP_KEY`, store keys, `registry-password`. Every branch can read a repository secret. The caller passes it as before (`npm-token: ${{ secrets.NPM_TOKEN }}`): GitHub looks it up in the environment of the job that uses it, and a job outside that environment gets an empty value. So these have to stay repository secrets: `NOTIFY_WEBHOOKS`, those for [private dependencies](#private-dependencies), and the `registry-password` of `rescan.yml`, for which a read-only one is enough.
4. **Trust the environment, not only the repository,** in cloud roles, the Vault role and at the registry: `:environment:production` at the end of `sub`. A role that trusts `:ref:refs/heads/main` is safe as it is, because only `main` gets that `sub`.
5. **Separate the credential for production manifests.** `cd.yml` pushes to the manifests repository, so its key can also change the production overlay there, unless that is in a repository or branch of its own which requires a pull request. `release.yml` takes `manifests-repository` and `manifests-ref` for that; give it another App or token than `cd.yml`.

Required reviewers add a person to this (Enterprise only, for private repositories). They don't replace the limits.

### Permissions a caller grants

GitHub checks the `permissions:` of every job in a called workflow against what the calling job grants, before the run starts. This includes jobs an `if:` would skip, so the caller has to grant the whole set even on pull requests. Each job inside still gets only what it asks for: stage jobs get `contents: read`, and the release and deploy jobs get the rest.

| Workflow | Calling job's `permissions:` |
|---|---|
| `ci.yml`, `cd.yml`, `docker.yml` | `{contents: write, packages: write, id-token: write, actions: read, security-events: write}` |
| `node.yml`, `ruby.yml`, `rust.yml`, `dotnet.yml` | `{contents: write, id-token: write, actions: read, security-events: write}` |
| `go.yml`, `terraform.yml` | `{contents: write, actions: read, security-events: write}` |
| `release.yml`, `promote.yml` | `{contents: write, packages: write, id-token: write}` |
| `deploy.yml`, `deploy-gce.yml` | `{contents: read, id-token: write}` |
| `rescan.yml` | `{contents: read, packages: read, id-token: write, security-events: write}` |
| `mobile.yml` | `{contents: read, actions: read, security-events: write}` |
| `mobile-release.yml` | `{contents: write, actions: read}` |
| `metrics.yml` | `{contents: read, deployments: read}` |
| `terraform-cost.yml` | `{contents: read, pull-requests: write}` |
| `terraform-stacks.yml` | `{contents: read, id-token: write, pull-requests: write, actions: read, security-events: write}` |

What each permission is for:
- `contents: write`: the git tag and GitHub release.
- `id-token: write`: OIDC, for the cloud logins, Vault `jwt`, trusted publishing (npm, crates.io, RubyGems, NuGet) and cosign keyless signing.
- `packages: write`: pushing to ghcr.io.
- `pull-requests: write`: the Infracost and Terraform plan comments, and reading reviews before an apply.
- `security-events: write`: SARIF upload to code scanning.
- `actions: read`: CodeQL and SARIF upload on private repositories, and `mobile-release.yml` reading the version CD built and downloading the signed Android build from the CD run.

Granting more than a workflow needs is harmless, because the jobs ask for less. Outside the token:
- **A private ci-steps repository** has to be shared: in its *Settings → Actions → General → Access*, allow repositories of the same owner. GitHub can't share a private repository's actions outside its owner or enterprise.
- **An organization that limits actions** must allow `zoro16/ci-steps/*` and the actions listed in [`.github/allowed-actions.txt`](.github/allowed-actions.txt): `actions/*`, `github/codeql-action`, `docker/build-push-action` and `ruby/setup-ruby` (and on Forgejo, Forgejo's artifact actions). Each is pinned by SHA, so "require SHA pinning" policies pass.
- **OIDC is trusted on the other side**: the AWS role's trust policy, the GCP Workload Identity pool, the Entra ID federated credential, the Vault `jwt` role, and the package registry's trusted publisher. Each names the caller's repository, and usually its branch or environment.
- **Approvals before a job runs** (required reviewers on an environment) exist in private repositories only with GitHub Enterprise; on Free, Pro and Team they work in public repositories. Without them, approval is the pull request review that branch protection requires, which `terraform-stacks.yml` checks again before it applies.
- **Pull requests from forks** get a read-only token, no OIDC token and no secrets, whatever the caller asks. The stage jobs run without them; release and deploy jobs must not run on fork pull requests (the examples run them only on pushes to `main`, `production` or a tag).
- **On Forgejo** `permissions:` is ignored: see [Forgejo](#forgejo).

### CI, CD and release for an app shipped as an image

Every language has two modes; ready-to-copy callers live in [`examples/`](examples):

- **Package** (`examples/<language>/`): `ci.yml` on pull requests, `release.yml` on a release tag on `main`, which runs the stages again on the tagged commit and publishes the package (npm, crates.io, RubyGems, NuGet, GoReleaser binaries, or a tag and GitHub release for Go and Terraform modules).
- **Image** (`examples/image/`): `ci.yml` (the language's stages, then the image's), `cd.yml` (push to ECR, deploy to dev and staging) and `release.yml` (a release tag on `main`: promote to production). Set `language:` to the app's language, or `none` for a repository that is only a Dockerfile.

Releases follow GitHub Flow: everything merges to `main`, and a release is a tag on `main` (see [Releases](#releases-a-tag-on-main)). `ci.yml` runs under act once per language against the fixtures (`test/workflows/standard.yml`).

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

and pass `version-config: services/api/GitVersion.yml` and `tag-prefix: api/v` to the workflow (the language pipelines, `docker.yml`, `release.yml`, `promote.yml` and `mobile-release.yml` take both; `ci.yml`, `cd.yml` and `mobile.yml` make no releases, so they take only `version-config`), with `on: … paths: ['services/api/**']` so each project's pipeline runs only for its changes. A commit that touches only `services/web` leaves the API's version alone (the self-test checks exactly that). GoReleaser reads tags itself and isn't monorepo-aware.

- **Images:** CD tags an image with the source tree it was built from, which is the whole repository's. So put a project's release tag on a commit its own CD ran on (the last one that changed the project). On a later commit, of another project, `release.yml` finds no image and says so.
- **`.trivyignore`:** CD reads the one in the image's build context. Pass the same file to `release.yml`, `promote.yml` and `rescan.yml` as `trivyignore: services/api/.trivyignore`.

### Build arguments and secrets

`docker.yml` (and `ci.yml`) take `build-args` and `build-secrets`. Build secrets are BuildKit secrets read from GCP Secret Manager, `id=projects/<project>/secrets/<name>[/versions/<v>]`, one per line; the Dockerfile reads them with `RUN --mount=type=secret,id=<id>` and they never land in an image layer. Only the release job reads them (it needs `gcp-workload-identity-provider`, and `gcp-service-account` with `secretmanager.secretAccessor`); pull-request builds get empty files, so stage jobs, which run untrusted code, never see a secret. For a frontend that bakes its env file into the bundle (Vite, CRA), build one image per environment.

`cd.yml` takes both too, with `gcp-workload-identity-provider` and `gcp-service-account`. Private packages need neither: see the next section.

### Private dependencies

Every pipeline that installs or builds takes two secrets, and hands them to each job that needs them:

- **`ssh-key`**: for dependencies in private git repositories on GitHub. Use a deploy key without write access, one per repository, and [name it after its repository](#ssh-keys-for-private-git-dependencies); several keys go into one secret, one after the other. git then uses it for that repository's `https://` addresses too, which is what Go and Terraform ask for. For many repositories, take one key of a machine user and name it after their owner (`ssh-keygen -C git@github.com:acme`): then it serves all `https://github.com/acme/…` addresses.
- **`dependencies-env`**: `NAME=value` lines, which become masked variables for the package manager. A name has letters, digits and `_` only. `true`, `false`, numbers of up to five digits, `GOPRIVATE` and Go's other settings, and names that end in `user` or `username` aren't masked: the runner hides a masked value everywhere, and drops every job output that contains it.

```yaml
jobs:
  ci:
    uses: zoro16/ci-steps/.github/workflows/ci.yml@v1
    permissions: {contents: write, packages: write, id-token: write, actions: read, security-events: write}
    with: {language: node, docker: true}
    secrets:
      ssh-key: ${{ secrets.DEPENDENCIES_SSH_KEY }}
      dependencies-env: ${{ secrets.DEPENDENCIES_ENV }}     # NPM_TOKEN=...
```

| Language | `dependencies-env` | In the repository |
|---|---|---|
| node: npm, Yarn 1 | `NPM_TOKEN=<token>` | `.npmrc`: `@acme:registry=https://npm.pkg.github.com` and `//npm.pkg.github.com/:_authToken=${NPM_TOKEN}` |
| node: pnpm | the same, and `PNPM_CONFIG_NPMRC_AUTH_FILE=.npmrc` (pnpm 11) or `NPM_CONFIG_USERCONFIG=.npmrc` (pnpm 10): without it pnpm [ignores `${…}` in a repository's `.npmrc`](https://pnpm.io/blog/2026/06/11/env-variables-in-repository-npmrc) | the same `.npmrc` |
| node: Yarn 2+ | `NPM_TOKEN=<token>` | `.yarnrc.yml`: `npmScopes: {acme: {npmRegistryServer: "https://npm.pkg.github.com", npmAuthToken: "${NPM_TOKEN-}"}}`; it doesn't read `.npmrc` |
| go | `GOPRIVATE=github.com/acme/*` | nothing; the code comes with `ssh-key` |
| rust | `CARGO_REGISTRIES_<NAME>_TOKEN=<token>` | `.cargo/config.toml` with the registry's index; crates from git come with `ssh-key` |
| ruby | `BUNDLE_RUBYGEMS__PKG__GITHUB__COM=<user>:<token>` | in the `Gemfile`, `source "https://rubygems.pkg.github.com/acme" do … end` around those gems; gems from git come with `ssh-key` |
| dotnet | `NuGetPackageSourceCredentials_<source>=Username=<user>;Password=<token>` | `nuget.config` with that source |
| terraform | `TF_TOKEN_app_terraform_io=<token>`; for `terraform-cost.yml`, `INFRACOST_TERRAFORM_CLOUD_TOKEN=<token>` | modules from git come with `ssh-key` |
| Gradle (mobile) | `ORG_GRADLE_PROJECT_<property>=<token>` | the repository's `credentials` read that property (`gprToken`, not `gpr.token`) |

In an image build nothing is exported. Each variable is a BuildKit secret with its name as the id, and the key is the build's SSH agent, in pull requests as well as in the release:

```dockerfile
RUN --mount=type=secret,id=NPM_TOKEN,env=NPM_TOKEN npm ci
RUN --mount=type=ssh bundle install
# Go and Terraform ask for https addresses: send them to SSH. Cargo needs CARGO_NET_GIT_FETCH_WITH_CLI=true.
RUN git config --global url."ssh://git@github.com/".insteadOf https://github.com/
RUN --mount=type=ssh GOPRIVATE=github.com/acme/* go mod download
```

(`env=` needs `# syntax=docker/dockerfile:1` at the top of the file. The image needs an SSH client and GitHub's host key in `known_hosts`. Only the first of several deploy keys works in there, because git in the build doesn't know the names.)

**Who can read them:** the jobs run the pull request's code and that of every dependency, so anyone who can push a branch can read these secrets. Give tokens that can only read packages. Pull requests from forks get no secrets, so they fail at the install; Dependabot's get only those you also store under *Settings → Secrets → Dependabot*.

**What a cache keeps:** the caches of `main` hold the private packages themselves (npm's, Gradle's, Bundler's, image layers), and every pull request can read them, one from a fork too. A public repository with private dependencies gives them away like that. Cargo's cache can hold more than packages: build scripts and macros may write the job's environment into `target/`, which is cached, so a token from `dependencies-env` can end up there. So that token must be one that everyone who can open a pull request may have. Never give Bundler a token for git addresses (`BUNDLE_GITHUB__COM`): git writes it into the cached clone. Use `ssh-key`.

### Compute Engine VMs without SSH

`deploy-gce.yml` (or the `deploy/gce` action after `auth/gcp`) deploys an image, pinned by digest, to a docker compose service on Compute Engine VMs:

1. GitHub OIDC → Workload Identity → a service account with two roles (no SSH key, no OS Login, no open port): `roles/compute.instanceAdmin.v1` on the VMs, and `roles/iam.serviceAccountUser` on the service account the VMs run as, without which Google refuses to change their metadata. As a custom role instead of the first: `compute.instances.get`, `setMetadata` and `getGuestAttributes`, and `compute.zoneOperations.get`.
   [`examples/gce-vm/cd.yml`](examples/gce-vm/cd.yml) is a caller: build, push to Artifact Registry, development, staging. The VM logs in to the registry with its own service account, so the image must be in a Google registry.
2. It sets instance metadata `ci-steps-deploy-<service>` = `{id, service, image}` on each VM.
3. The ci-steps agent on the VM (`deploy/gce/agent`, a systemd service) sees the change at once (metadata `wait_for_change`), refuses images not pinned by digest or outside its `ALLOWED_IMAGES` (registry host matched exactly, path on a `/` boundary) and services outside `SERVICES`, logs in to Artifact Registry as the VM's service account, pulls, writes `IMAGE_<SERVICE>=<image>` to the compose project's `.env`, runs `docker compose up -d <service>` and waits until the containers run that image and are healthy; without a healthcheck, until they have run for ten seconds without a restart (container logs stay in the VM journal, never in the report).
   Two deploys at once would overwrite each other's metadata, so the caller needs a `concurrency` group with `queue: max`, as in the example.
4. It reports `ok` or `failed: <reason>` in guest attribute `ci-steps/<service>`; the job waits for every VM and fails with the reason.

VM setup (once): docker with compose, `jq`, the compose file with `image: ${IMAGE_DEVELOPMENT:-…}` per service, `/etc/ci-steps/agent.env` (`examples/gce-vm/agent.env`), `examples/gce-vm/install-agent.sh`, metadata `enable-guest-attributes=TRUE`, and the VM's service account allowed to read the registry. Because the VM pulls and the agent only accepts your registry, someone who can write the metadata still can't run an arbitrary image. Tested against a mock of the metadata server and GCE API (`deploy-gce` in the self-test), not yet on a real VM.

### The `sub` claim: two formats

Cloud trust policies match the `sub` claim of GitHub's OIDC token, and a repository's tokens have one of [two formats](https://docs.github.com/en/actions/reference/security/oidc):

| Format | `sub` | Repositories |
|---|---|---|
| Immutable | `repo:acme@123456/infra@456789:ref:refs/heads/main` (owner id, repository id) | created, renamed or transferred after 2026-07-15, or opted in |
| By name | `repo:acme/infra:ref:refs/heads/main` | older ones that haven't opted in |

A policy written for one format doesn't match the other, so the sign-in is refused. Renaming or transferring an older repository changes its format: update its policies at the same time. To see which one a repository uses:

```sh
gh api repos/OWNER/REPO/actions/oidc/customization/sub   # use_immutable_subject, and sub_claim_prefix: how sub starts
```

Write the exact prefix, not a wildcard for the ids (`repo:acme*/infra*:…` also matches other owners and repositories). The `repository` claim is `acme/infra` in both formats, so the Vault role above needs no change.

### GCP: Workload Identity per environment, IAP SSH, Terraform cost

Two ways into GCP from a workflow, both keyless:

- **`auth/gcp`**: GitHub OIDC → Workload Identity → a service account (impersonation). Lock the provider to your organisation (`attribute_condition = "assertion.repository_owner_id == '<numeric id>'"`; the numeric id survives an org rename) and bind each service account to one repository **and GitHub Environment** (`principal://…/subject/repo:<org>@<org id>/<repo>@<repo id>:environment:<env>`, or `repo:<org>/<repo>:environment:<env>`: [two formats](#the-sub-claim-two-formats)). Only jobs that run in that environment can impersonate it. Any branch's workflow can name an environment, so [limit it](#who-can-release) to `main` or the release tags. Every ci-steps job that authenticates takes one: `docker.yml`'s release job (`environment`; `image-environment` in `cd.yml`), `deploy-gce.yml`, `deploy.yml`, `promote.yml`.
- **`auth/gcp-ssh`** (after `auth/gcp`): SSH to VMs through **IAP with OS Login** as that service account. A fresh key is registered with OS Login for `ttl` and removed by `auth/cleanup`; host keys come from the VM's guest attributes. The service account needs `roles/iap.tunnelResourceAccessor` and `roles/compute.osAdminLogin` on the VMs it deploys to (not project-wide), `roles/compute.viewer`, and `roles/iam.serviceAccountUser` on each VM's own service account. `deploy-gce.yml` with `method: iap-ssh` and `compose-dir` deploys this way, with nothing installed on the VM; `method: agent` (below) needs access to the VMs' metadata instead of SSH.

### SSH keys for private git dependencies

`auth/ssh` loads one or more private keys into an ssh-agent for the job and pins the servers' host keys: with no `known-hosts`, GitHub's, read from its API over TLS (never `ssh-keyscan`, which trusts whoever answers); otherwise the lines you give (`[git.example.com]:2222 ssh-ed25519 …` for a port). ssh, git and the package managers that run git (npm, pip, Go, Bundler, CocoaPods) then use it; cargo is set to fetch with git (`CARGO_NET_GIT_FETCH_WITH_CLI`).

A GitHub deploy key reads one repository, and the server only knows which once the key has logged in. So name each deploy key after its repository when you create it, `ssh-keygen -t ed25519 -C git@github.com:acme/lib.git` (or `ssh://git@git.example.com:2222/acme/lib.git`): that key is then offered for that repository only, through a host alias git's URL rewrites lead to (`git@`, `ssh://` and `https://` URLs alike), and the server's own name gets the other keys. The rewrites match by prefix, as git's `insteadOf` does: `acme/lib-core` needs a deploy key of its own when `acme/lib` has one. Keys must have no passphrase (they are secrets already). `auth/cleanup` stops the agent, removes the ssh config and blanks the variables.

```yaml
- uses: zoro16/ci-steps/auth/ssh@v1
  with:
    private-key: |
      ${{ secrets.LIB_DEPLOY_KEY }}
      ${{ secrets.PROTO_DEPLOY_KEY }}
- run: npm ci        # git+ssh://git@github.com/acme/lib.git resolves with LIB_DEPLOY_KEY
- if: always()
  uses: zoro16/ci-steps/auth/cleanup@v1
```

### Managed container services

`deploy/container` (after `auth/aws`, `auth/gcp` or `auth/azure`; the CLIs are on GitHub's runners) deploys an image pinned by digest and waits, `timeout` seconds at most, until the new version runs:

- **`platform: ecs`** (`cluster`, `service`): the service's current task definition with the new image becomes a new revision (its other settings and tags kept), then `update-service`. Done when that deployment is PRIMARY and COMPLETED; it fails on FAILED (the circuit breaker's reason and the latest service events are shown), on a rollback, or when another deploy takes over. Services on the CodeDeploy (blue/green) controller are refused. Permissions: `ecs:DescribeServices`, `ecs:DescribeTaskDefinition`, `ecs:RegisterTaskDefinition`, `ecs:UpdateService`, `ecs:TagResource` when the task definition has tags, and `iam:PassRole` on its task and execution roles.
- **`platform: cloud-run`** (`region`, optional `project`): `gcloud run services update --image --async`, then the service must be Ready on the new revision with all the traffic: a service that pins its traffic to an older revision fails with the command that moves it. Roles: `roles/run.developer`, `roles/iam.serviceAccountUser` on the service's runtime account, and `roles/artifactregistry.reader` on the image's repository.
- **`platform: container-apps`** (`resource-group`): `az containerapp update --image`, then the new revision must be Provisioned, Running and not Unhealthy, with all the traffic (revision mode Multiple keeps it on the old one unless the traffic follows the latest). Role: Contributor on the app, or on its resource group.

With sidecars, `container` names the one to update. The output `revision` is what now runs (the task definition ARN or the revision name), `url` the service's URL.

### Oracle Cloud

`auth/oci` writes an OCI config outside the workspace and points the OCI CLI at it (`OCI_CLI_CONFIG_FILE`, `OCI_CLI_PROFILE`, `OCI_CLI_AUTH`). Terraform's OCI provider and the SDKs read only `~/.oci/config`: it is linked to the job's config when there is none (an existing one is left alone, with a warning), and `OCI_AUTH`, `OCI_CONFIG_FILE_PROFILE` and `OCI_REGION` set the provider's `auth`, `config_file_profile` and `region`. `auth/cleanup` removes the link and the key.

- **`method: oidc`** (the default, no stored key; `id-token: write`): the job's GitHub OIDC token is exchanged at the identity domain's `/oauth2/v1/token` (RFC 8693, `requested_token_type=urn:oci:token-type:oci-upst`) for a session token valid for an hour, bound to an RSA key made in the job. Set up once in the identity domain: a confidential application allowed to exchange tokens (its client id and secret are the inputs), a service user with the groups your policies name, and an identity propagation trust with issuer `https://token.actions.githubusercontent.com`, GitHub's JWKS endpoint, that application among its OAuth clients, and an impersonation rule mapping your repository's `sub` to the service user. The client secret only lets the application ask; what the token may do is the trust's rule and the service user's groups.
- **`method: api-key`**: `user`, `private-key` and (checked against the key when given) `fingerprint`.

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

### An image from pull request to production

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
      app-id: ${{ vars.MANIFESTS_APP_ID }}  # GitHub App with contents write on the manifests repo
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
# .github/workflows/production.yml: a release tag on main (v1.4.0). Promote the image staging ran, release, deploy.
on: {push: {tags: ['v*']}}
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
      app-id: ${{ vars.MANIFESTS_APP_ID }}  # the App also needs pull requests write for this one
      production-overlay: apps/api/overlays/production   # opened as a pull request in the manifests repo
    secrets:
      app-private-key: ${{ secrets.MANIFESTS_APP_KEY }}
```

The `permissions` are the most any job inside asks for (GitHub checks that before running); the stage jobs themselves only get `contents: read` (plus `security-events: write` for SARIF), and secrets only reach the jobs that push, deploy or release. Each deploy runs in a GitHub Environment (`dev`, `staging`, `production`; renamable with `*-environment`): [limit each one](#who-can-release) to `main` or the release tags, trust that environment in its AWS role, and add required reviewers to gate staging or production. `ci.yml`, `cd.yml` and `release.yml` are built from `<language>.yml`, `docker.yml`, `deploy.yml` and `promote.yml`, which you can also call yourself for a different shape.

The AWS roles and what each must trust and may do. `sub` starts with the repository's prefix, in one of [two formats](#the-sub-claim-two-formats), and `aud` is `sts.amazonaws.com`:

| Role | `sub` ends with | Permissions |
|---|---|---|
| `push-aws-role` (`cd.yml`) | `:ref:refs/heads/main`, or `:environment:<image-environment>` if you set one | `ecr:GetAuthorizationToken`; on the image's repository `ecr:BatchCheckLayerAvailability`, `InitiateLayerUpload`, `UploadLayerPart`, `CompleteLayerUpload`, `PutImage`, `BatchGetImage`, `GetDownloadUrlForLayer` |
| `promote-aws-role` (`release.yml`) | `:ref:refs/tags/v*` (with `StringLike`), or `:environment:<promote-environment>` if you set one; `:ref:refs/heads/production` where a production branch releases | the same |
| `aws-role` (`rescan.yml`) | `:ref:refs/heads/main` (a schedule runs on the default branch) | `ecr:GetAuthorizationToken`; on the image's repository `ecr:BatchGetImage`, `GetDownloadUrlForLayer` |
| `dev-`, `staging-`, `production-aws-role` | `:environment:dev`, `:environment:staging`, `:environment:production` | `eks:DescribeCluster`, and an EKS access entry whose Kubernetes role may get, list, watch, create and patch what the overlay contains (`apply: true`), or only read it (Flux, below) |

A job in a GitHub Environment has the environment in `sub` and no branch, so a role that trusts `ref:refs/heads/main` refuses it, and the other way round.

On Azure, with `auth/azure` and steps of your own: pushing to ACR needs `AcrPush` on the registry; `auth/kubernetes` with `method: aks` needs *Azure Kubernetes Service Cluster User Role* on the cluster, and rights inside it (*Azure Kubernetes Service RBAC Writer* on the namespace, or a Kubernetes RoleBinding). `docker.yml` has no Azure login: give it `registry-username` and the secret `registry-password`, as for any registry other than ECR, Artifact Registry and ghcr.io.

How the pieces fit:
- **Overlays pin the digest.** `deploy/manifests` sets `images: [{name: api, newName: <ECR repo>, newTag: <version>, digest: sha256:…}]` in the overlay's `kustomization.yaml`; kustomize then runs `<repo>@<digest>`, so a moved tag can't change what runs. `image-name` must be the name the manifests use: an entry for any other name changes nothing, so `deploy/manifests` warns when it adds one, and with `apply: true` the job fails when the digest isn't in what it applied. Dev and staging are pushed to the manifests repo (retrying if another deploy pushed first); production is a pull request.
- **An older run can't undo a newer deploy.** When two merges overlap, or someone runs an old `cd.yml` run again, dev and staging keep the newer version, and the older run's deploy fails and says so; its image is still pushed and can be released. Production refuses an older version too with `production-mode: push` (`refuse-older`, on by default), for instance when a waiting release is approved after a newer one. To roll back on purpose, run that release with `refuse-older: false`, call `deploy.yml` with the older version and digest, or change the overlay. Don't add a `concurrency` group to `cd.yml` instead: GitHub drops all but the newest waiting run, and a dropped commit has no image to release.
- **Helm charts** (an Argo CD / Flux app with per-environment values files): point the overlay at the values file (`dev-overlay: apps/api/values-dev.yaml`) and set `image-name` to the image map's key (`image`, or `api.image` in an umbrella chart). `deploy/manifests` sets `repository`, `tag` and, if the chart has one, `digest`; otherwise the digest goes into the tag (`1.4.0@sha256:…`), which a `repository:tag` template renders as a pinned reference. `apply: true` needs a Kustomize overlay; Helm values are rendered by Argo CD / Flux. **Flux with a chart in the git repository:** set `reconcileStrategy: Revision` in the HelmRelease's `chart.spec`. By default Flux builds the chart again only when its version changes, so a new digest in a values file would never roll out.
- **Production runs the image staging ran.** CD tags every image `tree-<git tree hash>`. For a release tag, `promote.yml` looks up the image for the tagged commit's source tree and adds the release tags (`1.4.0`, `1.4`, `1`, `latest`) to that digest without rebuilding. With a production branch instead, merge commits, squash merges and fast-forwards all keep the tree of `main`; a fix committed only on `production` doesn't, and the release fails rather than ship an image nobody tested (build it on `main` first). Before tagging, it checks the image's cosign signature: it must come from a workflow run of this repository on `main` (CD signs by default) and name this same source tree, so someone who can only push to the registry can neither plant a `tree-*` image nor point the tag at an older signed one. `signed-ref` names another branch that CD runs on; `verify: false` promotes unsigned images and trusts the registry instead.
- **Registries with immutable tags** (Artifact Registry immutable tags, ECR `IMMUTABLE`): set `immutable-tags: true` on `cd.yml` and `release.yml` (or `docker.yml` / `promote.yml`). The moving tags `1.2`, `1` and `latest` are skipped; the exact version, `sha-*` and `tree-*` still work, so promotion is unchanged. If a tree was built before (a revert back to earlier content), its `tree-*` tag stays on the first image and production promotes that one. A re-run of an image job that already pushed fails, because its version tag exists: re-run only the failed jobs.
- **Running CD again on a released commit** doesn't touch the release. GitVersion then gives the commit the release's own version, so that build is pushed as `sha-*` and `tree-*` only, and `1.4.0` stays on the image production runs.
- **Licences** are checked by default (`vuln-scanners: vuln,misconfig,license` on `ci.yml`, `cd.yml` and the language workflows) and fail at the same severities as vulnerabilities: Trivy rates forbidden licences (AGPL and the like) CRITICAL and restricted ones (GPL, LGPL) HIGH. The source scan reads them from lockfiles that record them (npm's) and installed packages; Go, Rust, Ruby and Python lockfiles don't, so for those the image scan is the check. The image scan covers application dependencies only: OS packages (GPL coreutils) would flag every distro image. To allow one, list its name (`LGPL-2.1-only`) in `.trivyignore` in the project directory (the Docker build context for the image); to turn the check off, drop `license` from `vuln-scanners`.
- **Versions:** a release is the version of its tag. Builds on `main` get GitVersion's numbering, a pre-release of the next version (`1.4.1-3` after `v1.4.0`). With a production branch, give it a stable label in your `GitVersion.yml` (`calculation: {branches: {production: {regex: ^production$, label: '', increment: Patch, mode: ContinuousDeployment}}}`, GitVersion 7's layout; see `examples/GitVersion.yml`), or releases are tagged as pre-releases.
- **Wait for Argo CD** (`argocd-server`, `dev-argocd-application`, `staging-argocd-application`, secret `argocd-token`): after pushing, each deploy job polls Argo CD's API until the app has synced this commit (or a later one) and is Synced and Healthy on the new digest, so staging only starts once dev runs, and the notification reports the rollout, not just the commit. It fails early when the app turns Degraded on this deploy, or the sync of this commit fails, and at once on a bad token. The token needs only `applications, get` (an Argo CD account with `apiKey`, policy `p, role:ci, applications, get, */*, allow`), and the runner must reach the API server: a self-hosted runner, or the API exposed with TLS. Production in `release.yml` is a pull request by default and can't be waited on; with `production-mode: push`, set `production-argocd-application`.
- **Wait for Flux** (`dev-flux-kustomization`, `staging-flux-kustomization`; `production-flux-kustomization` in `release.yml`, with `production-mode: push`): Flux has no API server of its own, so each deploy job reads Flux's objects in the cluster with the environment's AWS role (`*-aws-role` and `*-cluster`, the same EKS login as `apply`). It waits until the Kustomization has applied this commit (or a later one) and is Ready, and the Deployments, StatefulSets and DaemonSets it applied have rolled out, one of them on the digest. It follows what the Kustomization applies, a few levels down: a Kustomization that applies other Kustomizations (Flux's usual layout) waits for them to apply the same commit, and a HelmRelease it applies (a Helm values overlay) must be Ready on this deploy, so pointing at the top one works. It fails early when Flux fails to build or apply this commit, when a workload passes its `progressDeadlineSeconds`, and when a HelmRelease stalls or rolls back on this deploy (one an earlier deploy left rolled back waits for the next attempt). `*-flux-helm-release` names a HelmRelease the Kustomization doesn't list. Without `flux-reconcile: true` a deploy reaches the cluster at the source's next poll, so allow for that interval in `flux-timeout`. The role's Kubernetes identity (an EKS access entry or `aws-auth` group) needs only this:

  ```yaml
  apiVersion: rbac.authorization.k8s.io/v1
  kind: ClusterRole
  metadata: {name: ci-flux-wait}
  rules:
    - {apiGroups: [kustomize.toolkit.fluxcd.io], resources: [kustomizations], verbs: [get]}
    - {apiGroups: [helm.toolkit.fluxcd.io], resources: [helmreleases], verbs: [get]}
    - {apiGroups: [apps], resources: [deployments, statefulsets, daemonsets], verbs: [get, list]}
    # flux-reconcile: true also patches the Kustomization, the HelmRelease and the source:
    # - {apiGroups: [source.toolkit.fluxcd.io], resources: [gitrepositories, ocirepositories, buckets], verbs: [get, patch]}
    # and adds patch to the first two rules.
  ```
- **Vulnerabilities after the build.** CD scans each image once, and new CVEs keep being published. `release.yml` scans the exact digest again before tagging it (`scan: true`): fixable HIGH/CRITICAL ones stop the release. `rescan.yml` (see `examples/image/rescan.yml`) scans the latest release's image on a schedule and posts to chat when it finds fixable ones. Every scan also lists the HIGH/CRITICAL vulnerabilities that have **no fix**: they don't fail anything (`ignore-unfixed`), but they appear as a warning and in the run summary, per package with Trivy's status. `will_not_fix` or `end_of_life` there means no fix is coming: replace the package or the base image. CVEs accepted in `.trivyignore` are listed too (`--show-suppressed`).
- **Metrics.** Every unit-test action writes a summary table on the run page: tests passed, failed and skipped (parsed from the runner's own summary: go test, cargo test, RSpec / Minitest, dotnet test, terraform test, node --test, Jest, Vitest) and line coverage when the run leaves a report (Go always; Istanbul `coverage-summary.json`, `lcov.info`, SimpleCov or Cobertura from your own test setup). `metrics.yml` (see `examples/image/metrics.yml`) reports DORA metrics from the deployments GitHub records for each `environment:` job. In pull-request mode a production "deployment" is the PR being opened, and a failure is a failed deploy run, not an incident.
- **Apply from the workflow** (`apply: true`) assumes the environment's AWS role, writes a kubeconfig for the EKS cluster and `kubectl apply`s the overlay (server-side), waiting for rollouts. It isn't available with `mode: pr`; there Argo CD / Flux applies on merge, or a workflow in the manifests repository runs `auth/aws` → `auth/kubernetes` (`method: eks`) → `deploy/kubernetes` on push.

### Releases: a tag on main

Releases follow GitHub Flow (trunk-based). Everything merges to `main`, CD deploys `main` to dev and staging, and a release is a tag on `main`: `on: {push: {tags: ['v*']}}`, as in every `release.yml` under `examples/`.
- **The tag is the version.** `v1.4.0` releases 1.4.0; `tag-prefix` sets the `v` (`api/v` in a monorepo).
- **A version belongs to one commit.** Releasing a version whose tag or release is of another commit fails. In a monorepo (a `tag-prefix` with a `/`) it is a warning, because commits outside the project keep its version.
- **The tag must be on a commit of `main`.** `version/tag` refuses any other tag, because CI and CD never ran on its commit. That is the default branch; where it is `develop` and releases are tagged on `main`, set `release-branch: main` on the language's workflow or `docker.yml`.
- **An environment limited to `main` refuses the release,** because the job runs on the tag: allow the tags `v*` ([table](#who-can-release)).
- **What a tag releases:**
  - Images: the digest that staging ran is promoted, and production is a pull request in the manifests repository.
  - Packages: the stages run again on the tagged commit before publishing.
  - Mobile apps: the store builds CD uploaded for that commit are promoted.
- **Protect `refs/tags/v*` with a ruleset**, so only release managers can create release tags. `version/tag` refuses a tag outside `main`, but it runs from the tagged commit's own workflow, which whoever wrote that commit can change: it catches mistakes, the ruleset stops people.
- **A draft release** of that version stops a release that has files to attach, because a run that was killed while uploading leaves one: delete the draft and run the job again. Without files it is left alone, with a warning that it isn't published.
- **A production branch still works**, for repositories that haven't moved: use `on: {push: {branches: [production]}}`, and copy `examples/GitVersion.yml` so its releases get plain versions.

**A project that already has versions** needs a release tag before its first run. GitVersion counts from the newest one, and without any it starts at 0.0.1: `cd.yml` would then build 0.0.1-58 and refuse to deploy that over the 1.7.0 that is running, and the App Store doesn't take a version below the live one. So tag the commit that is live, `git tag v1.7.0 <commit>` (`api/v1.7.0` in a monorepo), and push the tag; the next build is 1.7.1-N. Use a commit from before `release.yml` was added: GitHub runs the workflows of the tagged commit, so nothing is released. Where the live commit is unknown, `next-version: 1.7.1` in `GitVersion.yml` does the same.

`test/release-tag.sh` checks `version/tag`, and that every release workflow uses it.

### Mobile apps

[`mobile.yml`](.github/workflows/mobile.yml) and [`mobile-release.yml`](.github/workflows/mobile-release.yml) build a React Native, Expo, Capacitor (Ionic), Cordova or native app for **Google Play**, **Huawei AppGallery** and the **App Store**. Copy the three callers from [`examples/mobile/`](examples/mobile). Cordova and Capacitor must be dependencies of the project (`cordova`, `@capacitor/cli` in `package.json`), not only installed on a laptop.

- **`ci.yml`, on pull requests.** Runs JS lint, type check and tests (the Node actions), Android Lint and JVM unit tests, and the scans. Then builds both apps to prove they compile: an unsigned AAB and an iOS simulator build. No secrets.
- **`cd.yml`, on every push to `main`** (`release: true`). Runs the same stages, then signs each build and uploads it to the store's testers: Play's internal track, the AppGallery draft and TestFlight. `versionName` and `CFBundleShortVersionString` are GitVersion's X.Y.Z. The build number is the commit count of `main` plus `build-number-offset`, the same on Android and iOS; set the offset above the last number you uploaded by hand.
- **`release.yml`, on a tag `v1.4.0` on `main`.** Releases the builds CD uploaded for that commit, with no new build:
  - Play moves that versionCode to `production`, staged with `play-user-fraction` if you set it.
  - The App Store submits that TestFlight build for review.
  - AppGallery gets the signed package CD kept (artifact `android-signed`, 90 days) and submits it. It has one draft per app, so `cd.yml` and `release.yml` share a `concurrency` group: an upload from `main` can't take the release's place.
  - The workflow then creates the tag's GitHub release.

  It can be run again: a build that is in review or released already is no error. After a rejection Apple keeps the submission open, and only a person can send it again, in App Store Connect.

  The tag must be the X.Y.Z that CD built, because it is fixed inside the builds. CD records it, and a release with another number stops before any store. To go from 1.4.1 to 1.5.0, get CD to build 1.5.0 first: merge with `+semver: minor` in the commit message.

Secrets reach only the job that uses them. The keystore goes to a signing job that checks out no code and builds nothing, and each store's key goes to its upload job; put them in the `stores` environment, with required reviewers where your plan has them. Limit that environment to the branch `main` (CD) and the tags `v*` (the release). The notify jobs run in no environment, so `NOTIFY_WEBHOOKS` must be a repository secret; the same goes for `BUILD_FILES` and the two secrets for private dependencies, which the checks read. iOS can't work that way, because Xcode signs while it builds. So on CD the iOS build job gets the certificate and profiles, while on pull requests it gets nothing and builds for the simulator. Expo apps build on the runner after `expo prebuild`, with no EAS account. Versions set in `app.json` or `build.gradle` are overridden by CI's values, and no project file is changed.

What each store needs:
- **Google Play:** a service account with release permissions in Play Console, and its JSON key. The API can't create an app, and it refuses uploads to one that is still a draft: upload the first build by hand and roll it out.
- **AppGallery:** an AppGallery Connect API client (client ID and secret). If the app uses Google Play services, give it a `huawei` product flavor that uses HMS and set `huawei-flavor`. If that flavor has its own applicationId, give it to `mobile-release.yml` as `appgallery-package-name`. AAB uploads need AppGallery's app signing; otherwise set `appgallery-format: apk`.
- **App Store:** an App Store Connect API key (key ID, issuer ID, `.p8`). For manual signing, also a distribution certificate (`.p12`) and the provisioning profiles. iOS jobs need a macOS runner; `runs-on-macos` picks it. Apple raises the oldest Xcode it accepts about once a year: `xcode-27` is GitHub's image with Xcode 27, and `macos-latest` still has Xcode 26. TestFlight hands a build to nobody until it has the export compliance answer: put `ITSAppUsesNonExemptEncryption` in `Info.plist`, or set `uses-non-exempt-encryption`. An open version (a new app's 1.0, or a rejected one) gets the released number, because Apple keeps only one open.

One app per repository: two calls of `mobile.yml` in one run upload artifacts of the same names, and `mobile-release.yml` finds the signed build by name and commit.

Status: both apps are built, and the Android one signed, in a test repository on GitHub, and the iOS unit tests and the emulator run there too. The store uploads ran against stubs of the three APIs only, and iOS signing has not run with a real certificate, so expect fixes on an app's first upload.

#### Files for the build

`.env`, `google-services.json`, `GoogleService-Info.plist` and `agconnect-services.json` often aren't in the repository. Put them in one secret, `build-files`, a line `path=base64` for each, with paths from `working-directory`:

```sh
for f in .env android/app/google-services.json android/app/agconnect-services.json ios/App/GoogleService-Info.plist; do
  echo "$f=$(base64 <"$f" | tr -d '\n')"
done | gh secret set BUILD_FILES
```

Pass it as `build-files: ${{ secrets.BUILD_FILES }}` to `mobile.yml`, in `ci.yml` as well as `cd.yml`. They are written before the app is checked, tested and built. Where `android/` and `ios/` are generated (Expo without native projects, Cordova's `platforms/`), put them beside `package.json` instead and name them in the app's config (`android.googleServicesFile`, `ios.googleServicesFile`): a file in `android/` would keep `expo prebuild` from making the project, so the build refuses it. What they hold ends up in the app, where anyone can read it: no server keys.

#### Crash reports

Google Play and App Store Connect get the symbols with the upload. For another service, such as Sentry or Crashlytics, the run keeps them as artifacts: `android-symbols` (R8's `mapping.txt`, React Native's source map) and `ios-symbols` (dSYM).

### Terraform stacks

`terraform-stacks.yml` is for a repository of Terraform root modules ("stacks"), each applied in several environments, where a script in the repository (the *driver*, `scripts/tf` by default) knows the targets, where their state is and how CI treats them. ci-steps runs the pipeline around the driver, and the driver stays the repository's, so a laptop and CI run the same commands. For a module, use `terraform.yml`. Caller: [examples/terraform-stacks/terraform.yml](examples/terraform-stacks/terraform.yml).

| Event | What runs |
|---|---|
| pull request | fmt, the driver's `check`, `validate` for the stacks that aren't planned, `lint/workflows`, a Trivy misconfiguration scan, and a plan of each affected target with `plan-role`, as one comment per target |
| push to `branch` (`main`) | an apply of each affected target that the driver allows after a merge, with `apply-role` and only the plan reviewed in the merged pull request. The other targets are listed as waiting for a manual apply |
| workflow_dispatch | a plan of one target; then, started from `branch`, its apply with the plan id that the plan run printed. Or a drift check |
| schedule | a drift check, which fails for every target whose plan isn't empty. Messages only for failures |

**Two roles, and ci-steps makes sure they differ.** A plan runs the pull request's code: Terraform providers and `external` data sources execute during a plan, with the plan's credentials.
- `plan-role` and `apply-role` must be different roles, or the run fails before anything else. The same account and role name count as the same role, whatever the letter case or path.
- Plans and drift checks sign in with `plan-role`. Only the apply job uses `apply-role`, only on `branch`, never for a pull request, and only with a plan id.
- Every run that can't apply (pull requests, other branches) first asks AWS STS for `apply-role` with its own OIDC token. If STS hands it out, the run fails, because the apply role's trust policy would let a pull request change infrastructure.

That last check exists because the workflow isn't the boundary: on a pull request, GitHub runs the workflow files of the pull request, which can be edited to call STS directly. Only the trust policies stop that, so they must say (the repository's prefix in `sub` comes in [two formats](#the-sub-claim-two-formats)):

```jsonc
// plan role: pull requests and every branch (plans, drift checks)
"Condition": {
  "StringEquals": {"token.actions.githubusercontent.com:aud": "sts.amazonaws.com"},
  "StringLike": {"token.actions.githubusercontent.com:sub": ["repo:acme@123456/infra@456789:pull_request", "repo:acme@123456/infra@456789:ref:refs/heads/*"]}
}
// apply role: main only
"Condition": {
  "StringEquals": {"token.actions.githubusercontent.com:aud": "sts.amazonaws.com",
                   "token.actions.githubusercontent.com:sub": "repo:acme@123456/infra@456789:ref:refs/heads/main"}
}
```

Different role names aren't enough on their own; what counts is what each role can reach:
- **The plan role is read-only all the way down.** Plans don't take the state lock (`-lock=false`; the apply plans again under the lock), so the plan role needs to read the state (`s3:GetObject`, `kms:Decrypt`) but not write the lock table. If the stacks' providers assume a role in each account, a plan must assume a read-only one there. A plan role that may assume the role the providers apply with has the apply role's power under another name. The driver chooses the providers' role, for example from the command it was given.
- **Values from `tf-vars`** of six characters or more are replaced by `***` in the plan comment and the summary. Mark such variables `sensitive = true` all the same: a value the plan shows in another form (encoded, or in part) isn't recognised.
- **Read-only still reads secrets.** The state and the plan hold every secret the stacks manage, in plain text, so a pull request can read them through the plan role.
- **The apply role** may assume the roles that change things, and nothing but `branch` can assume it.

**Only the reviewed plan is applied.** The plan comment records the pull request's last commit and the plan id. After a merge, a target is applied only when all of these hold:
- the pushed commit is the merge of a pull request;
- someone with write access to the repository approved its last commit, and no reviewer's latest review asks for changes. The approval doesn't count from whoever opened the pull request, wrote one of its commits or pushed one ("Update branch" is a push too), nor from a member of the organization who can only read;
- this workflow's comment for the target has a plan of that commit (comments by people are ignored);
- the plan on `branch`, made again under the state lock, has the same id (`apply --plan-id`).

Otherwise nothing is applied, and the run says to plan and apply by hand. This works on every GitHub plan. Require the `result` check and an approval in the branch protection of `branch`, and add CODEOWNERS for production settings. When two merged pull requests change the same target before it is applied, the later plan contains both changes. It is refused, and the target is applied by hand.

**What a reviewer can rely on.** The plan comment helps to read a change; it proves nothing. The pull request's own code runs while the plan is made (providers, `external` data sources), in the job that writes the comment, so it can make the comment say anything. Review the code. What protects you is the second plan, made on `branch` from the merged code: it must have the same id, or nothing is applied.

**Self-hosted runners.** Plans of pull requests and applies must not share a machine that keeps its state between jobs: what a pull request's code leaves there runs again next to the apply role. Use runners that serve one job each (GitHub-hosted ones do). ci-steps keeps the driver away from the job's environment files, but that doesn't separate two jobs on one machine.

**When an apply is stopped.** Cancelling the run sends Terraform one interrupt, and so does reaching `timeout-minutes`, five minutes before the end. Terraform then finishes the resource it is working on, writes the state and releases the lock. GitHub gives a cancelled job about ten seconds before it kills it, so a slow resource can still leave the lock behind: check that no apply is running, then `terraform force-unlock <id>` with the id from the next run's error, and plan again before anything else. Applies of one target wait for each other, all of them (`queue: max`).

**Starting out:** merge the driver first, in a pull request of its own, then the workflow, and only then require `result`. Plans use the base branch's driver, so a pull request that brings both fails.

**The driver** runs from the repository root, with `TF_REPO` set to it. On a pull request it is the base branch's copy (`driver-from-pr: true` runs the pull request's own), so the pull request can't change the script that lists the targets, computes the plan ids and writes the comments:

| Command | Must |
|---|---|
| `check` | fail on a broken layout, with no cloud access |
| `changed BASE HEAD --json --for plan\|merge` | print a JSON array of the affected targets for that job: `{"target", "runner" (labels as JSON), "region", "kubectl"}`, of which only `target` is required |
| `changed BASE HEAD --for validate\|manual` | print target names, one per line |
| `list --json --for drift`, `settings TARGET` | the drift targets, and one target's entry |
| `validate NAME…` | validate those targets, with no cloud access |
| `plan TARGET --report FILE -- ARGS` | plan; write a Markdown report to FILE, and `changed=true\|false`, `summary=…` and `plan_id=…` to `GITHUB_OUTPUT` |
| `apply TARGET --plan-id ID --report FILE -- ARGS` | plan again, and apply only if the plan's id is still ID; the same outputs |

A plan id is a fingerprint of the plan's changes, so the same changes give the same id. No plan file is kept between the plan and the apply: it holds secrets in plain text, and the apply plans again anyway. `tf-vars` (`TF_VAR_<name>=<value>` lines) reaches only the driver. For production, pin the workflow by commit (`terraform-stacks.yml@<sha> # v1.14.0`); the actions it calls are of that same commit, as in every standard pipeline. GitHub only: the plan comments and reviews have no Forgejo version yet.

Status: tested against a stub driver and stubs of the GitHub API, OIDC and STS, and locally against a real driver with a stub `terraform`. It hasn't signed in to AWS yet.

### A sandbox account for integration tests

`integration-test/terraform` destroys what it creates, unless the job is cancelled or times out. `integration-test/aws-reaper` sweeps the sandbox account those tests run in, on a schedule, with [aws-nuke](https://github.com/ekristen/aws-nuke) (the version in `lib/tools.txt`, checksum checked). It removes **everything** in the account except what it keeps, so only point it at an account used for nothing else. In this example the schedule removes and a run by hand is a dry run: run it by hand first, and read its summary.

The workflow:

```yaml
on:
  schedule:
    - cron: '0 3 * * *'
  workflow_dispatch:
permissions:
  contents: read
  id-token: write
jobs:
  reap:
    runs-on: ubuntu-latest
    timeout-minutes: 60
    steps:
      - uses: zoro16/ci-steps/auth/aws@v1
        with:
          role-to-assume: arn:aws:iam::123456789012:role/ci-sandbox-reaper
          region: eu-central-1
      - uses: zoro16/ci-steps/integration-test/aws-reaper@v1
        with:
          account-id: '123456789012'
          blocklist: 210987654321 109876543210   # production, the management account
          keep: |
            S3Bucket s3://acme-sandbox-tfstate
          dry-run: ${{ github.event_name == 'schedule' && 'false' || 'true' }}
```

- **Before anything runs:** the session must be an assumed role in `account-id`, `account-id` must not be in `blocklist` (which must name at least one account), and every type in `keep` and `exclude` must be one aws-nuke knows. aws-nuke then checks again: the account must be the one in its config and have an account alias (`aws iam create-account-alias`) without `prod` in it.
- **Kept:** the role the job runs as and its policies, the account's own that are attached to it too (reading them needs `iam:ListAttachedRolePolicies`; without it there is a warning, so tag them), the GitHub OIDC provider, anything tagged `ci-steps-keep=true` (`keep-tag`) with a tagged role's policies, and the `keep` lines (`<type> <name>`, `*` a wildcard; `aws-nuke resource-types` lists the types, and a dry run shows the names). Keep the Terraform state bucket and lock table, and whatever the account's baseline needs (Control Tower, SSO, Config roles), or exclude their types.
- **Regions:** `AWS_REGION` and `global` (IAM, CloudFront, Route 53) by default; `all` for every enabled region.
- A dry run lists what would go in the job summary. The output `found` counts it, and `failed` counts what could not be removed, which fails the step. `unlisted` names the types aws-nuke could not list, with a warning: resources of these may be left. The reaper role needs to delete whatever the tests create; scope it to this account only, in a trust policy for the schedule's workflow on the default branch.

### Scanner results without GitHub Code Security

Code scanning (CodeQL, and SARIF uploaded by any scanner) is free on public repositories. Private repositories need GitHub Code Security, part of GitHub Advanced Security and paid per active committer. Nothing has to be set for either case:
- **The check.** Each action that would use code scanning asks the repository's code scanning API whether it is available. If GitHub gives no answer (an outage, a rate limit), it asks again. After four tries a public repository runs CodeQL anyway; a private one skips it for that run, with a warning, and never fails for it.
- **Where it isn't:** CodeQL and the SARIF upload are skipped with a warning. CodeQL's licence doesn't cover private code without Code Security, so it isn't run at all. The other scanners still run and still fail the build. Their findings appear on the run page as a table and as file and line annotations on the pull request, and the standard pipelines keep every SARIF file as a `sarif-<language>` artifact (`sarif-docker`, `sarif-stacks`, `sarif-mobile`, `sarif-mobile-lint`, `sarif-rescan-<image>-<tag>`; with a `working-directory`, its name at the end: `sarif-node-services-api`; two calls in one run for the same directory need different `artifact-name`s), which you can import into a self-hosted tool such as DefectDojo.
- **Public repositories,** and private ones with Code Security, keep uploading.

`codeql: false` skips CodeQL and uploads without the check. On .NET, Ruby and Rust it also saves the runner of the static-analysis job, whose only tool is CodeQL.

### Secrets in the git history

Every pipeline with a `vuln-scan` stage searches the whole git history for secrets (gitleaks), on all branches. A secret that was committed once and deleted later is still in every clone, so it fails the stage.

1. Revoke the secret. Rewriting the history doesn't help once others have pulled it.
2. Accept the old commit: add the line the error message gives (`<commit>:<file>:<rule>:<line>`) to `.gitleaksignore` at the repository root.

Two places that `git log` leaves out are searched as well: files that `.gitattributes` marks as binary or `-diff`, and lines typed while a merge conflict was resolved (those still in the files today).

As a step, `vuln-scan/common` needs `actions/checkout` with `fetch-depth: 0`, or `history: false` to scan only the files as they are now.

### Files that change what a scan reports

A pull request can edit the files a scanner reads from the repository. Put them in CODEOWNERS, so that the people who own security review them:
- `.trivyignore`, `.gitleaks.toml`, `.gitleaksignore`: accepted findings. What `.trivyignore` hides is listed: vulnerabilities in the table, misconfigurations and licences in a notice and the run summary.
- `.hadolint.yaml`, `.github/zizmor.yml`, `.github/actionlint.yaml` and the linters' own files: rules turned off. `lint/workflows` says so when there is an `actionlint.yaml`.
- `.yarnrc.yml`: what `yarn npm audit` ignores (`npmAuditIgnoreAdvisories`).
- The workflow that calls ci-steps: `skip`, `codeql: false` and the severities. The required check passes when a stage is skipped.
- `GitVersion.yml`: which version a commit gets.
- `trivy.yaml` is not read. It can skip whole directories without a trace, so `vuln-scan/common` ignores it, with a warning. Use `.trivyignore` and the action's inputs.

### Time limits

Every job of a standard pipeline stops after two hours at most, instead of GitHub's six. `ci.yml`, `cd.yml` (its image), `docker.yml`, `mobile.yml` and the language pipelines take another limit as `timeout-minutes`; in `terraform-stacks.yml` that is the limit of one target's plan or apply (60 minutes), and `role-duration-seconds` must be longer. The others are fixed: 120 minutes for a deploy and a store upload, 60 for a promotion and a rescan, 30 for the metrics and the Terraform cost. A job that reaches its limit ends the run: nothing after it runs, and nothing is released. Chat messages report it like a failure.

### Checks to require

`ci.yml`, `mobile.yml` and `terraform-stacks.yml` end with a job `result`, which fails when any job before it failed or was cancelled. Require that one check in the branch protection of `main` (*Settings → Rules*): for a caller whose job is `ci`, it is called `ci / result`. The other jobs come and go with the inputs, and a required check that doesn't run blocks every merge. A skipped one counts as passed.

Don't put `paths:` on a workflow whose check is required: GitHub doesn't start it when nothing matches, and the pull request waits for the check forever. In a monorepo with one workflow per project, require a check of a workflow without `paths:`, such as one that calls `ci.yml` for the projects that changed.

### Checking your own workflows

`ci.yml` runs `lint/workflows` on the calling repository (`workflow-lint: true`, the default). It runs actionlint, then zizmor, which looks for script injection, unpinned or impostor actions, broad permissions, persisted credentials and cache poisoning. zizmor fails the build from `medium` severity (`fail-on`), and its pin policy comes from the repository's `.github/zizmor.yml`. Without one, `lint/workflows` uses its own: every action pinned by commit, except ci-steps' `@v1`. A `.github/zizmor.yml` of your own replaces that, so it needs the same `unpinned-uses` block as `lint/workflows/zizmor.yml` if you call `@v1`. As a step: `- uses: zoro16/ci-steps/lint/workflows@v1`.

## Forgejo

The composite actions run on **Forgejo Actions** (and Gitea's), tested so far against stubs only; no Forgejo instance has run them yet.

- **Resolving `uses:`.** Forgejo looks up `owner/repo@ref` on its `DEFAULT_ACTIONS_URL` (data.forgejo.org), not GitHub. Either set `[actions] DEFAULT_ACTIONS_URL = https://github.com` in the instance's `app.ini`, which also makes `actions/checkout` and the rest resolve, or mirror this repo and its pinned actions on the instance. A single action can also be named by URL: `uses: https://github.com/zoro16/ci-steps/release/github@v1`.
- **Runner image.** The actions need bash, git and curl. jq is downloaded when missing, as it is in the default `node:*-bookworm` image. Steps that run scanners or Docker in containers (`vuln-scan/common`, `vuln-scan/docker`, the Docker actions) need a Docker CLI and daemon: use Forgejo's docker-in-docker setup or mount the host's socket.
- **What changes on Forgejo:**
  - `release/github` creates the release and uploads assets through Forgejo's API, using the job's token.
  - Code scanning doesn't exist there. CodeQL and SARIF uploads are skipped with a warning, and findings go to the job summary instead.
  - `deploy/manifests` finds an existing pull request by its branch.
  - `lint/workflows` checks `.forgejo/workflows` too and accepts actions named by URL.
  - `cost/terraform` can't post its PR comment (Infracost has no Forgejo support), so the cost appears in the summary only.
  - `metrics/dora` fails: Forgejo records no deployments.
- **OIDC** (`auth/vault` with `jwt`, the cloud logins) needs `enable-openid-connect: true` on the job (Forgejo 15 or newer) instead of `permissions: id-token: write`.
- **The standard pipelines are GitHub-only.** They pass builds between jobs with `actions/upload-artifact` v4, which refuses servers other than GitHub. They also rely on environments, `permissions:` and code scanning, which Forgejo doesn't have. Finally, Forgejo runs a reusable workflow from another instance as one job. [`examples/forgejo/`](examples/forgejo) wires the mobile stages from the actions instead (`ci.yml`, `cd.yml`, `release.yml`), using Forgejo's own artifact actions.

## Conventions

`test/conventions.sh` enforces the mechanical rules in CI, and `test/pins.sh` checks that every pinned SHA really is the tag its comment names. `test/compat.sh` compares every action and workflow with the last release: a removed action, workflow, input, output or secret, a newly required input or secret, or a changed workflow input type fails CI (unless a commit says `+semver: major`). Dependabot (`.github/dependabot.yml`) bumps the pinned actions, and Renovate (`renovate.json`) bumps the container images pinned by digest inside scripts. Both wait 7 days after a release before proposing it. These rules are fixed for `v1`; breaking one means `v2`.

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
- **Standard pipelines call this repo's actions as `$/<path>`,** and callers write `zoro16/ci-steps/<path>@v1`. The conventions check verifies this, that the path exists, that only declared inputs are passed and that required ones are set.
- **Everything is pinned.** Third-party actions use full commit SHAs and container images use digests. Downloaded binaries are checksum-verified on every run. The npm tools actions install (corepack, npm itself) have exact versions, without a checksum of our own.
- **Secrets stay off command lines,** which other users of a machine can read: they go to programs on stdin, in the environment or in files only the job's user can read. The exceptions take them no other way: `dotnet nuget push`, Infracost's comment and macOS's `security`. `test/conventions.sh` checks it.
- **Few third-party actions.** [`.github/allowed-actions.txt`](.github/allowed-actions.txt) lists every action ci-steps may call, with its owner and the reason it stays: GitHub's own, and the vendor's where a script can't do the job. `test/allowed-actions.sh` fails CI on any other `uses:`, and on a listed action nothing uses any more. Logins are ci-steps' own scripts on `lib/auth.sh`: each exchanges the job's OIDC token with the provider (AWS STS, Google STS and IAM, GKE, Entra ID through `az`, nuget.org, RubyGems, crates.io), retries throttling and outages, and on a refusal says which of the token's claims (`sub`, `aud`, `environment`) the trust policy saw.
- **One way to download a tool.** [`lib/tools.txt`](lib/tools.txt) holds each tool's default version, URL and SHA-256 for each platform (linux and darwin, amd64 and arm64, and musl where the vendor builds for it): jq, kubectl, Terraform, Infracost, container-structure-test, rustup-init, cosign, GitVersion, GoReleaser, Buildx, bundletool and the Android command-line tools. `tool_fetch`/`tool_install` (`lib/common.sh`) download into the cache once and check the sum on every run. A version input that isn't pinned is checked against the checksums the vendor publishes (or GitHub's digest of the release asset), with a notice; a range (`7.x`, `~> v2`, `latest`) takes the newest pinned version. `test/tools.sh` checks every pin against the vendor's published checksums, and `test/tools.sh print NAME VERSION` writes the lines for a new version.
- **Portable bash.** Scripts need bash 3.2, not 4 or 5, and only the POSIX options of the tools they call, so they run on macOS and on BusyBox (Alpine) as on Ubuntu. `lib/common.sh` has the helpers in their place: `read_lines` (for `mapfile`), `rewrite` (for `sed -i`), `version_sort` (for `sort -V`), `sha256_of`. `test/portable.sh` fails CI on bash 4 features and GNU-only flags in scripts and `run:` steps; a line that only runs on Ubuntu says so with a `# portable:` comment.

## Notes

- Secrets go to env vars only. Composite actions can't declare dynamic outputs, and outputs that contain secrets don't cross jobs.
- `auth/vault` reads each path once, so a dynamic engine (database, ldap, aws) gives a matching username/password pair.
- Set `CI_STEPS_CACHE` to a persistent directory (for example on self-hosted runners) to keep the Trivy DB, tool binaries, rustup and apt downloads between runs. Unset, they go to `RUNNER_TEMP` (rustup: its usual home).
- **Release actions share the job with the build.** `npm publish`, `cargo publish`, `gem build` and `dotnet pack` run project code (lifecycle scripts, `build.rs`, proc-macros, MSBuild targets) in the same job that holds the publish credential or `id-token: write`. `release/crate` hides the token and the runner vars from its build, but nothing in one job is isolated from the rest of it. When build-time dependencies aren't trusted, build and test in a job with no `id-token: write` and no secrets, then publish from a separate job with no build step.
- Release actions rewrite the version in the checkout (`package.json`, `Cargo.toml`, `version.rb`) and don't commit it: the tag is the source of truth.
- Env names like `PATH`, `LD_*`, `GITHUB_*` and `NODE_OPTIONS` are refused.

## Licence

All rights reserved: see [LICENSE](LICENSE). The repository is public so that it can be read and called, but using it needs the written permission of its owner.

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

act runs in a copy of your checkout under `~/.cache/ci-steps`, uncommitted changes included, so nothing a job rewrites reaches your files. act doesn't know `$/` yet, so it gets the standard pipelines from a snapshot of the same files in which those actions are `zoro16/ci-steps/...@v1`.

Everything is downloaded once and reused: action repos (act offline mode), the Trivy DB, the tools of `lib/tools.txt` and the .NET SDK (in `~/.cache/ci-steps`), Node (act's `act-toolcache` volume), and the npm and buildx caches (act's cache server). Logs go to `~/.cache/ci-steps/logs/`. Under act, OIDC, CodeQL and SARIF upload don't exist; the workflow skips those checks there.

CI (`.github/workflows/self-test.yml`) runs:
- `lint/workflows` on this repository (actionlint and zizmor, and a workflow with an injection that must fail), shellcheck, the conventions check, the pin check, the compatibility check against the last release and the release-tag check;
- the action allowlist (`test/allowed-actions.sh`), every pin in `lib/tools.txt` against the vendor's checksums and an install of each tool (`test/tools.sh`), the logins against a stub of AWS STS, Google STS, IAM and GKE, Entra ID (a fake `az`), nuget.org, RubyGems and crates.io (`test/logins.sh`: retries, refusals, and that no token reaches the log), and the portability check (`test/portable.sh`);
- the script tests again on bash 3.2 in Alpine (BusyBox) and on macOS;
- the auth tests against OpenBao **and** Vault;
- `auth/ldap` against OpenLDAP (LDAPS, StartTLS, and the refusals for a wrong password, cleartext and an untrusted CA), `auth/kerberos` against an MIT KDC, and `auth/oidc-exchange` against Keycloak (client credentials, then a real RFC 8693 exchange);
- `auth/kubernetes` and `deploy/kubernetes` against k3s (kubeconfig and service-account token logins, a rollout, RBAC scoping, cleanup);
- GitVersion, and vuln-scan against generated bad fixtures (the gates must fail);
- `release/github` against a stub `gh` (`test/release-github.sh`) and a stub of Forgejo's API (`test/forgejo.sh`, which also covers the jq download);
- what private dependencies need (`test/dependencies.sh`): variables, BuildKit secrets, files inside the project only, and nothing of them in the log;
- what must not count as success (`test/outcomes.sh`), and what must: a deploy Argo CD or a VM hasn't made, a container that keeps crashing, Yarn 1's exit code, a cost Infracost could not work out, a message about jobs that didn't run;
- what must not pass unnoticed (`test/guards.sh`): empty inputs, missing lockfiles, a `trivy.yaml` in the scanned repository, secrets among a program's arguments, a release tag of another commit;
- `setup/rust` when `rustup` fails, and `vuln-scan/dotnet`'s severity threshold (`test/toolchains.sh`);
- the Terraform stacks actions against a stub driver and stubs of the GitHub API, OIDC and STS (`test/terraform-stacks.sh`): the same role for plan and apply refused, an apply role that trusts pull requests caught, the targets of each event, the base branch's driver on pull requests, and the reviewed-plan checks (author's approval, approval of an older commit, read-only approvers, approvers who wrote or pushed a commit, comments written by people, an older plan);
- the store build number on histories of 3 to 1,000 commits and the version CD recorded (`test/build-number.sh`), `release/npm`'s visibility and provenance against a fake npm (`test/npm-publish.sh`), and `deploy/manifests` refusing an older version, also when the newer one lands mid-push (`test/manifests.sh`);
- mobile, on a fixture Android app: `setup/android`, `build/android` (versionCode and versionName checked in the AAB and APK), `sign/android` (with a wrong key that must fail), `lint/android` and `unit-test/android` (with a failing test that must fail), and the three store actions against stubs of the Play, AppGallery and App Store Connect APIs (`test/stores.sh`, which also runs the iOS-side scripts on macOS's bash 3.2). `mobile.yml` runs end to end;
- the full stage set for every language on a fixture project. Publishing runs as a dry run, except NuGet (a real push to a folder feed) and Docker (a real push to a throwaway registry, then a digest check on every tag);
- every language's standard pipeline end to end, with the release job as a dry run, and `ci.yml` for an image (stage jobs only, since its release is covered above). The subdirectory secret-history scan must find a leak that was committed and later deleted;
- under act only, `test/workflows/standard.yml` (`ci.yml` once per language, as the callers in `examples/` use it), `deploy.yml` and `rescan.yml`;
- on GitHub only, CodeQL for node, go, ruby, rust and csharp.

It also runs every Monday, because what it depends on changes without a commit: runner images, registries, the vendors' downloads. `outdated.yml` runs then too: it fails when a tool in `lib/tools.txt` or a scanner image is more than 30 days behind the vendor's newest release (`test/outdated.sh`); Dependabot watches the actions.

`self-release.yml` (manual) releases this repo with its own actions and moves the major tag, only once `self-test.yml` has passed on that commit.
