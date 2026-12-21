# ci-steps — Plan

A library of reusable GitHub Actions **composite actions**. Each action is one CI step. Callers build their own workflows by putting steps in whatever order they need.

**Stages:** auth → version → lint → unit test → integration test → static analysis → vulnerability scan → deploy → release.
**Languages:** Ruby, Node.js, C#, React Native, Terraform modules, Rust, Go, Docker.
**Versioning:** GitVersion for every language.

---

## 1. Core decision: composite actions, not reusable workflows

| | Composite action | Reusable workflow |
|---|---|---|
| Unit of reuse | **Steps** | **Jobs** |
| Caller controls the order | ✅ Steps run in the order they're written | ⚠️ Only through `needs:` between jobs |
| Workspace | ✅ Shared: same runner and checkout | ❌ Fresh for each job; files move as artifacts |
| Can declare `services:` | ❌ The caller declares them | ✅ |
| Can read `secrets.*` | ❌ The caller passes them as inputs | ✅ |
| Has `post:` cleanup | ❌ Needs an explicit cleanup step | n/a |

Composite actions are the core building block. Optional "golden path" reusable workflows, built from the same actions, come later (phase 5).

---

## 2. Repo layout

```
ci-steps/
├── auth/
│   ├── aws/  azure/  gcp/  oci/        # cloud OIDC federation
│   ├── vault/                          # HashiCorp Vault and OpenBao
│   ├── oidc-token/                     # raw GitHub OIDC JWT for any audience
│   ├── oidc-exchange/                  # SSO IdPs: Okta, Entra ID, Keycloak, Auth0, Dex…
│   ├── kerberos/                       # Active Directory (kinit from keytab)
│   ├── ldap/                           # OpenLDAP / AD bind check and credential export
│   ├── registry/                       # container and package registries
│   ├── kubernetes/                     # kubeconfig / k8s context
│   ├── ssh/                            # ssh-agent for private git dependencies
│   ├── command/                        # escape hatch: any command that prints credentials
│   └── cleanup/                        # revoke and wipe; run with if: always()
├── version/                            # GitVersion (all languages)
├── setup/{ruby,node,dotnet,react-native,terraform,rust,go,docker}/
├── lint/{…same…}/
├── unit-test/{…}/
├── integration-test/{…}/
├── static-analysis/{…}/
├── vuln-scan/
│   ├── common/                         # trivy fs + gitleaks, for every language
│   └── {…}/
├── deploy/{container,terraform,react-native,kubernetes}/
├── release/{github,gem,npm,nuget,crate,goreleaser,app-store,docker}/
├── test/fixtures/{ruby,node,dotnet,react-native,terraform,rust,go,docker}/
└── .github/workflows/self-test.yml
```

Usage looks like `uses: zoro16/ci-steps/lint/go@v1`. Each language gets its own directory, so there is no big `case $language` script.

---

## 3. Conventions (every action)

- **Setup is separate.** `setup/<lang>` installs the toolchain and caches dependencies. Stage actions assume setup already ran, so nothing is installed twice in one job.
- **Standard inputs:**
  - `working-directory`: for monorepos.
  - `command`: replaces the default command. This is the escape hatch.
  - `args`: extra flags.
- **Outputs.** Anything an action produces is exposed as an output (`semver`, `digest`, `url`, …). Secrets are the exception: they go to env vars only, because composite outputs can't be dynamic and outputs holding secrets are dropped between jobs.
- **SARIF.** Static-analysis and vuln-scan actions upload SARIF to GitHub code scanning (`upload-sarif: true` by default).
- **Pinned dependencies.** Third-party actions are pinned by commit SHA. Renovate or Dependabot bumps them.
- **Secrets as inputs.** Secrets are always passed in as inputs and are never echoed. Any secret an action fetches at runtime is masked with `::add-mask::` before it is used.
- **Shell.** `bash` with `set -euo pipefail`. Windows-only steps (C#) also offer `pwsh`.

---

## 4. Auth (cross-cutting)

### 4.1 Rules

1. **OIDC first.** If a target accepts GitHub's OIDC token, no long-lived secret is stored. The caller job needs `permissions: id-token: write`.
2. **Short TTLs.** Credentials last 15–60 minutes, scoped to one job.
3. **Masking.** Every fetched value is passed through `::add-mask::` *before* it reaches `$GITHUB_ENV` or `$GITHUB_OUTPUT`.
4. **Explicit cleanup.** Composite actions have no `post:` step, so callers add `auth/cleanup` with `if: always()`. It:
   - revokes Vault/OpenBao tokens,
   - runs `kdestroy`,
   - removes kubeconfig and docker config,
   - runs `ssh-agent -k`.

   This matters on self-hosted, non-ephemeral runners.
5. **Environment gates.** Deploy and release auth should use GitHub Environments with required reviewers. OIDC trust policies should match the `environment:` claim, not just the repo.
6. **Tight OIDC trust conditions.** Match `sub` to `repo:org/name:environment:prod` (or `ref:refs/heads/main`). Never use a wildcard for the whole org.

### 4.2 Auth actions

| Action | Mechanism | Built on | Outputs / effect |
|---|---|---|---|
| `auth/aws` | OIDC → `AssumeRoleWithWebIdentity` | `aws-actions/configure-aws-credentials` | AWS env creds; optional role chaining |
| `auth/azure` | OIDC federated credential (Entra ID) | `azure/login` | az CLI session and ARM env vars for Terraform |
| `auth/gcp` | Workload Identity Federation | `google-github-actions/auth` | ADC file plus `gcloud` setup |
| `auth/oci` | API key from Vault, or OIDC where available | oci CLI config | `~/.oci/config` |
| `auth/vault` | Vault **and OpenBao** (API-compatible). Methods: `jwt` (GitHub OIDC, the default), `approle`, `kubernetes`, `ldap`, `userpass`, `token` (`cert` later) | `curl` + `jq` against the HTTP API that both share (no third-party action) | Secrets mapped to masked env vars; token saved for cleanup |
| `auth/oidc-token` | Fetch the GitHub OIDC JWT with a custom `audience` | `actions/github-script` / `ACTIONS_ID_TOKEN_REQUEST_URL` | `token` output for any custom STS |
| `auth/oidc-exchange` | **SSO IdPs.** RFC 8693 token exchange, or `client_credentials` | `curl` + `jq` | Access token from Okta / Entra ID / Keycloak / Auth0 / Dex / Authentik |
| `auth/kerberos` | **Active Directory.** `kinit -kt` with a keytab (base64 input), plus generated `krb5.conf` | `krb5-user` | Kerberos ticket for SQL Server, SMB, WinRM, AD-joined APIs |
| `auth/ldap` | **OpenLDAP / AD.** LDAPS bind to verify the service-account creds, then export them | `ldapsearch` | `LDAP_BIND_DN` / `LDAP_BIND_PASSWORD` env (masked) |
| `auth/registry` | Container registries: GHCR, ECR, ACR, GAR, Docker Hub, Harbor, Quay. Package registries: npm, NuGet, RubyGems, crates.io, Go private modules (`GOPRIVATE` + netrc) | `docker/login-action`, cloud-specific helpers; **trusted publishing via OIDC** where the registry supports it | Logged-in docker config, `.npmrc`, `nuget.config`, `~/.gem/credentials`, cargo token |
| `auth/kubernetes` | kubeconfig from cloud (EKS/AKS/GKE), Vault, or a raw input | `azure/k8s-set-context`, cloud CLIs | `KUBECONFIG` |
| `auth/ssh` | Deploy key or user key for private git deps | `webfactory/ssh-agent` | Loaded agent plus `known_hosts` |
| `auth/command` | **Escape hatch.** Runs any user command that prints JSON `{"ENV_NAME": "value", …}` | bash + `jq` | Every value masked, then exported. Covers 1Password CLI, Doppler, Infisical, Bitwarden, AWS SSO helpers, custom scripts |
| `auth/cleanup` | Revoke and wipe everything above | | |

### 4.3 How "SSO", AD and LDAP fit into CI

CI jobs have no browser, so interactive SSO (a SAML or OIDC login page) cannot run in a pipeline. The patterns below are the ones that work:

- **SSO / IdP (Okta, Entra ID, Keycloak, …).** Register GitHub (`https://token.actions.githubusercontent.com`) as a trusted federated identity in the IdP, then use `auth/oidc-exchange` to swap the GitHub JWT for an IdP token. If the IdP can't federate, fall back to a client-credentials app registration.
- **AWS IAM Identity Center ("AWS SSO")** is for humans. CI should use `auth/aws` with an IAM role trusted for GitHub OIDC.
- **Active Directory:**
  - Preferred: **Vault/OpenBao LDAP secrets engine**, which issues dynamic or rotated AD service-account passwords. The job then uses `auth/vault`.
  - For Kerberos-only resources: `auth/kerberos` with a keytab stored in Vault, not in GitHub secrets.
  - If AD is synced to Entra ID: `auth/azure`.
- **OpenLDAP.** Same as AD: Vault/OpenBao `ldap` auth method or LDAP secrets engine first. Use `auth/ldap` direct bind only when a tool needs raw bind creds.

**Recommended topology:** GitHub OIDC → Vault/OpenBao (`jwt` auth) → *everything else*, i.e. cloud creds, LDAP/AD creds, DB creds and registry tokens. Then GitHub stores **zero** long-lived secrets, and Vault policies map repo/environment claims to what each repo may access.

---

## 5. Version (GitVersion, all languages)

- Uses `gittools/actions/gitversion/setup` and `gitversion/execute`.
- Needs the full history (`fetch-depth: 0`). The action fails with a clear message when the clone is shallow.
- Outputs: `semver`, `major-minor-patch`, `full-semver`, `major`, `prerelease-label`, `informational-version`, `sha`, … (GitVersion's values, kebab-case names)
- `apply: true` lands in phase 2, together with the language actions it writes into.
- With `apply: true` it writes the version into the project:

| Language | Applied to |
|---|---|
| Ruby | `lib/**/version.rb` (pattern input) |
| Node | `npm version --no-git-tag-version` |
| C# | `-p:Version=` property, or GitVersion.MsBuild |
| React Native | `versionName`/`versionCode` (Android) and `CFBundleShortVersionString`/`CFBundleVersion` (iOS). The build number is the commit count or `github.run_number` |
| Rust | `cargo set-version` |
| Go | Nothing written; `-ldflags "-X main.version=…"` is injected at build |
| Terraform module | Nothing written; git tag only |
| Docker | Image tags (`1.2.3`, `1.2`, `1`, `sha-abc123`) and OCI labels `org.opencontainers.image.version` / `.revision` |

---

## 6. Tooling matrix

| | Lint | Unit | Integration | Static analysis | Vuln scan | Release |
|---|---|---|---|---|---|---|
| **Ruby** | rubocop | rspec / minitest | rspec `--tag integration` | brakeman (Rails), CodeQL | bundler-audit | `gem push` (trusted publishing) |
| **Node** | eslint, prettier `--check` | jest / vitest | same runner, integration config | `tsc --noEmit`, CodeQL | `npm audit`, osv-scanner | `npm publish --provenance` (trusted publishing) |
| **C#** | `dotnet format --verify-no-changes` | `dotnet test --filter Category!=Integration` | `--filter Category=Integration` | Roslyn analyzers (`TreatWarningsAsErrors`), CodeQL, optional Sonar | `dotnet list package --vulnerable --include-transitive` | `dotnet pack` + `nuget push` |
| **React Native** | eslint, prettier, `tsc` | jest | Detox / Maestro (iOS needs macOS, opt-in) | CodeQL | `npm audit`, osv-scanner | Fastlane / EAS to App Store and Play |
| **Terraform module** | `fmt -check`, `validate`, tflint | `terraform test` with mock providers | `terraform test` / Terratest against a sandbox account | checkov, trivy config | trivy config | git tag + GitHub release |
| **Rust** | `cargo fmt --check`, `clippy -D warnings` | `cargo test --lib` | `cargo test --test '*'` | clippy pedantic, CodeQL | cargo-audit, cargo-deny | `cargo publish` (trusted publishing) |
| **Go** | golangci-lint | `go test -short ./...` | `go test -tags integration ./...` | `go vet`, staticcheck (via golangci-lint), CodeQL | govulncheck | goreleaser |
| **Docker** | hadolint | container-structure-test | `docker compose up --wait` + smoke tests | dockle, hadolint (strict) | trivy image / grype, plus SBOM via syft | buildx multi-arch push, cosign keyless signing, SBOM + provenance attestations |

All languages also get `vuln-scan/common` (Trivy fs + gitleaks).

### Docker details

- `setup/docker`: `docker/setup-qemu-action` and `docker/setup-buildx-action`, with GHA layer cache (`cache-from/to: type=gha`).
- Build once, then test and scan **that** image: load it locally for tests, push after scanning passes. Never rebuild between scan and push.
- `release/docker`:
  - pushes by digest,
  - signs with `cosign sign` (keyless, using the GitHub OIDC token),
  - attaches the SBOM and SLSA provenance (`docker/build-push-action` `sbom: true`, `provenance: mode=max`),
  - outputs `image-digest`.
- The `vuln-scan/docker` severity gate is an input: `fail-on: CRITICAL,HIGH`.

---

## 7. Deploy and release (kept narrow)

Deploy targets vary too much to cover every case. Ship only these and add others on demand:

- `deploy/container`: update an image tag on a target (ECS / Cloud Run / Container Apps), selected with an input.
- `deploy/kubernetes`: `kubectl apply` / `helm upgrade --install` / kustomize, using `auth/kubernetes`.
- `deploy/terraform`: `plan` (posted as a PR comment), then `apply` behind an environment gate. This is for root modules; reusable modules don't deploy.
- `deploy/react-native`: Fastlane beta lanes (TestFlight / Play internal).

`release/github` creates the tag and GitHub release from GitVersion output, with generated notes. The registry-specific release actions (gem, npm, nuget, crate, goreleaser, app-store, docker) run after it.

---

## 8. Example caller workflow

```yaml
name: ci
on: [push, pull_request]

permissions:
  contents: write
  id-token: write          # OIDC for auth/* and cosign
  security-events: write   # SARIF upload

jobs:
  ci:
    runs-on: ubuntu-latest
    environment: ${{ github.ref == 'refs/heads/main' && 'prod' || '' }}
    services:              # composite actions can't declare services
      postgres: { image: postgres:16, env: { POSTGRES_PASSWORD: test }, ports: ["5432:5432"] }
    steps:
      - uses: actions/checkout@v4
        with: { fetch-depth: 0 }

      - id: secrets
        uses: zoro16/ci-steps/auth/vault@v1
        with:
          url: https://bao.internal.example.com   # Vault or OpenBao
          method: jwt
          role: ci-${{ github.event.repository.name }}
          secrets: |
            secret/data/ci/sonar token | SONAR_TOKEN

      - uses: zoro16/ci-steps/auth/aws@v1
        with: { role-to-assume: arn:aws:iam::123456789012:role/ci-deploy, region: eu-west-1 }

      - id: v
        uses: zoro16/ci-steps/version@v1

      - uses: zoro16/ci-steps/setup/go@v1
      - uses: zoro16/ci-steps/vuln-scan/common@v1   # order is the caller's choice
      - uses: zoro16/ci-steps/lint/go@v1
      - uses: zoro16/ci-steps/unit-test/go@v1
      - uses: zoro16/ci-steps/integration-test/go@v1
      - uses: zoro16/ci-steps/static-analysis/go@v1

      - uses: zoro16/ci-steps/setup/docker@v1
      - id: img
        uses: zoro16/ci-steps/release/docker@v1
        if: github.ref == 'refs/heads/main'
        with:
          image: 123456789012.dkr.ecr.eu-west-1.amazonaws.com/api
          version: ${{ steps.v.outputs.semver }}

      - uses: zoro16/ci-steps/release/github@v1
        if: github.ref == 'refs/heads/main'
        with: { version: ${{ steps.v.outputs.semver }}, token: ${{ github.token }} }

      - uses: zoro16/ci-steps/auth/cleanup@v1
        if: always()
```

---

## 9. Testing this repo

- `test/fixtures/<lang>/` holds tiny projects that pass every stage. Selected stages also get one deliberately failing fixture (lint error, known vulnerable dependency) to prove the gates actually fail.
- `self-test.yml` runs each `stage × language` against its fixture as a matrix on every PR.
- Auth tests:
  - Vault and OpenBao dev servers run as service containers (jwt and approle methods).
  - OpenLDAP runs as a service container (bind check).
  - Kerberos uses an MIT KDC container.
  - Cloud OIDC actions are tested against a sandbox account, on `main` only.
- `actionlint` and `zizmor` (a workflow security linter) run on the repo itself.

## 10. Versioning this repo

- Uses GitVersion on itself. Tags are `v1.2.3` plus a moving major tag `v1`.
- Removing or renaming an input is a breaking change and requires `v2`.
- The major tag only moves after `self-test` passes.
- README per action, generated with `action-docs`.

---

## 11. Phases

**Phase 1 (done, 2026-12-16):** the actions below, plus `test/auth.sh` and `.github/workflows/self-test.yml` / `release.yml` (now `self-release.yml`). Changes from the original plan:
- `auth/vault` calls the HTTP API with curl and jq instead of `hashicorp/vault-action`.
- `vuln-scan/common` runs Trivy and gitleaks from digest-pinned container images, not marketplace actions (`gitleaks-action` needs a paid license for org repos).
- zizmor is not wired into CI yet.

| Phase | Scope | Done when |
|---|---|---|
| 1 ✅ | `version`, `vuln-scan/common`, `release/github`, `auth/vault` (+OpenBao), `auth/oidc-token`, `auth/command`, `auth/cleanup`, self-test harness | One real repo uses them |
| 2 ✅ | Full stage set for the **two most-used languages** (Node.js + Docker), plus `auth/registry` and the cloud auth (aws/azure/gcp) you actually use | Two real repos migrated |
| 3 ✅ | Fix the input conventions from phase 2 pain points | Conventions written down and checked in CI |
| 4 ✅ | Remaining languages (mostly copy-and-adapt), Docker, `auth/kerberos`, `auth/ldap`, `auth/oidc-exchange`, `auth/kubernetes` | All matrix cells that apply are filled (React Native native builds pending, see below) |
| → v1 | Push; GitHub CI green (OIDC, CodeQL, SARIF, cosign); one real repo per language family migrated; tag `v1` | The phase 1–2 "done when" criteria actually met |
| 5 ✅ | Optional golden-path reusable workflows per language | Each tested end to end under act (release as a dry run) |

Not every cell of the 8 languages × 9 stages matrix applies (e.g. deploy for a Terraform module or library crate). Build only the cells someone needs.

---

**Phase 2 (done, 2026-12-16):** Node.js and Docker stage sets, `auth/aws`, `auth/azure`, `auth/gcp`, `auth/registry`. The whole `self-test.yml` also runs locally under nektos/act. Changes from the plan:
- New `build/docker` step: build once and load locally, so unit, integration, static and vuln steps test the same image.
- `release/docker` rebuilds from the shared GHA layer cache, so it does not push the exact scanned image. Upgrade path: push by digest to a staging tag, scan it, then retag.
- `version` has no `apply` input. Each release action writes the version where it's used (`npm version` in `release/npm`, tags and labels in `release/docker`).
- `auth/registry` covers container registries only. npm auth lives in `setup/node` (`registry-url` + `NODE_AUTH_TOKEN`) and `release/npm` (token or trusted publishing).
- SBOMs come from BuildKit attestations at release, not syft in vuln-scan.
- container-structure-test has no checksum upstream, so its SHA-256s were recorded on first download.
- `version` pins GitVersion 7.0.2 and installs the .NET 10 SDK only when the runner lacks it.
- `test/act.sh` runs the whole self-test locally as GitHub Actions under nektos/act. Everything is fetched once: action repos (offline mode), Trivy DB and tool binaries (`CI_STEPS_CACHE`), and act's tool-cache volume and cache server. A full local run takes about 3 minutes.
- Cloud auth actions are thin wrappers and are only lint-tested. They need real cloud accounts for an end-to-end test (planned: sandbox accounts on `main`).

**Phase 3 (done, 2026-12-16):** the conventions are frozen and documented in the README's "Conventions" section, and `test/conventions.sh` enforces them in CI. It checks names, kebab-case, descriptions and defaults, SHA pinning, and that no `${{ }}` appears inside `run:`. Renames made before v1:
- `version` outputs are now kebab-case: `semver`, `major-minor-patch`, `prerelease-label`, …
- `vuln-scan/common` `path` → `working-directory`.
- Every gate threshold is now `fail-on` (it replaces `severity`, `audit-level`, `exit-level` and `failure-threshold`).
- `unit-test/docker` `config` → `configs`.
- Scanners now output their SARIF paths.

There are no generated per-action READMEs: each `action.yml` description plus the README table is the reference.

`v1.0.0` / `v1` were tagged at the end of phase 3 and then **removed** (they were never pushed). The phase 1 and 2 "done when" criteria (real repos using the actions) weren't met, and nothing had run on GitHub-hosted runners. `v1` waits for the "→ v1" row above.

**Phase 4 (done, 2026-12-17):** the Go, Rust, Ruby, .NET and Terraform-module stage sets, `auth/oidc-exchange`, `auth/ldap`, `auth/kerberos`, `auth/kubernetes`, `deploy/kubernetes` and `static-analysis/codeql`. Every new job passes under act against real servers: OpenLDAP with a throwaway CA, an MIT KDC built from `test/fixtures/kdc`, Keycloak 26 with a real RFC 8693 exchange, and k3s. Changes from the plan:
- **`static-analysis/codeql`** is generic (`language` input) and replaces `static-analysis/{ruby,rust,dotnet}`. Only Node (type check) and Go (staticcheck) have their own static-analysis action, because they add a non-CodeQL tool.
- **No `vuln-scan/{ruby,rust,terraform}`.** `vuln-scan/common`'s Trivy already reads `Gemfile.lock` and `Cargo.lock` and checks Terraform misconfig. `vuln-scan/go` (govulncheck reachability) and `vuln-scan/dotnet` add something Trivy doesn't.
- **No static-analysis, release or deploy for Terraform modules.** Misconfig is vuln-scan's job, and a module release is a git tag (`release/github`). Root-module `deploy/terraform` (plan/apply with a backend) is left for when someone needs it.
- **Stage steps that run one command** share `lib/run.sh` (`command` overrides the default). The lint/unit/integration defaults are listed in the README.
- **Toolchains install themselves when missing,** because self-hosted and act runners lack them. Terraform, kubectl and rustup-init are checksum-verified and kept in the tool cache or `CI_STEPS_CACHE`. apt packages (`ldap-utils`, `krb5-user`) go through `apt_install`, which also caches with `CI_STEPS_CACHE`.
- **Trusted publishing (OIDC) everywhere it exists:** crates.io (`rust-lang/crates-io-auth-action`), RubyGems (`configure-rubygems-credentials`), nuget.org (`NuGet/login`). Each also takes a token.
- **`test/pins.sh`** checks that every pinned SHA is the commit its `# vX.Y.Z` comment names. It was added after a mistyped SHA got past the 40-hex check.
- **`deploy/kubernetes` is kubectl only.** Helm users run `helm upgrade --install --wait` themselves, because wrapping it would add nothing.
- **React Native: not done.** The JS side works with the Node actions. Native Android/iOS builds, Detox/Maestro tests and store releases need a decision first: Expo EAS or bare fastlane, Android only or iOS too (macOS runners cost about 10×). They can't be tested here (no Android SDK or macOS), so they're left out rather than shipped untested.
- **Known gaps:** `release/goreleaser` only runs as a snapshot (a real run needs a pushed tag). The cloud kubeconfig methods (eks/aks/gke) and trusted publishing need real accounts and are lint-only. `auth/kerberos` and `auth/ldap` are Linux-only.

**Phase 5 (done, 2026-12-17):** reusable workflows `.github/workflows/{node,go,rust,ruby,dotnet,terraform,docker}.yml`. Each stage is its own job, chained with `needs:` (version → lint → unit-test → integration-test → static-analysis → vuln-scan → package → release). Stage jobs get no secrets and no OIDC token; `release` publishes the artifact the `package` stage built. Every job after `version` runs on `!cancelled() && !failure()`: the default `success()` counts every ancestor, so one stage skipped by an input would otherwise skip the rest of the chain (package and release included). Docker passes the built image between stages as an artifact (`docker save`/`docker load`), so every stage tests the same image. This is the job-level isolation the phase 4 security review asked for. Decisions and findings:
- **Self-reference is `zoro16/ci-steps/<path>@v1`.** A reusable workflow's `github` context belongs to the caller. The only way to find its own repo and SHA is OIDC claims, which would put `id-token: write` back into the build job. Forks rename the reference with one sed (README).
- **Release actions gained prebuilt-artifact modes:** `release/npm` `package` (a tarball, no lifecycle scripts), `release/gem` `gem`, `release/nuget` `package-dir`, `release/crate` `verify: false`, and `release/github` `dry-run`.
- **`version` `disable-normalization` now defaults to `auto`:** normalization is skipped only when the clone has no remote.
- **Bugs the golden runs found in `vuln-scan/common`:**
  1. With a subdirectory `working-directory`, the gitleaks history scan mounted a non-repo and silently scanned 0 commits. It now scans the repo history limited to that path and fails if there is no git checkout. A regression test commits and then deletes a fake key.
  2. Trivy reported lockfiles inside installed gems (`vendor/bundle`). Those and `node_modules` are now skipped.
- **Artifact actions are at the latest (upload v7, download v8).** act 0.2.99's artifact server only speaks the v4 protocol (`unknown field "mime_type"`), so `test/act.sh` serves v4's code under the pinned SHAs. Drop that shim when act catches up.
- **`test/act.sh` serves `zoro16/ci-steps@v1`** from a throwaway v1-tagged snapshot of the working tree through act's offline action cache. `--local-repository` makes act clone every action in memory, and codeql-action alone exhausted RAM. After each job it restores the fixture files the job rewrote.
- **The conventions check now covers workflows too:** calls to this repo's actions must name an existing action, pass only declared inputs and set every required one. It caught a misplaced `dry-run` input on its first run.
- **Security review fixes, after the phase 5 commit:**
  - The self-test's golden jobs run under act only. On GitHub, `zoro16/ci-steps` would resolve to whoever owns that name, with a write token.
  - Release jobs no longer restore caches the ci job could have written: Go module/build cache, Rust cache, Docker GHA layer cache.
  - The subdirectory history scan keeps gitleaks' `--full-history --all`. Without them, a secret added and removed on a merged side branch was missed; proven by the regression test failing with the old options.
  - `vuln-scan/common` now fails when gitleaks logs `ERR`, because gitleaks exits 0 with "no leaks found" when its `git log` fails.
- **Not covered:** the `docker` workflow's release job locally (the same steps are tested in the `docker` job), GoReleaser through the `go` workflow (`git tag` would touch the local repo under act; GoReleaser snapshots are tested in the `go` job), and `environment:` with an empty name. Whether GitHub accepts an empty environment needs the first GitHub run.

**After phase 5 (2026-12-17): CI / CD / release split.** Driven by the common setup: CI on pull requests, CD on merge to `main` (image to ECR, deploy dev then staging by updating a Kustomize overlay in a separate manifests repository, applied to EKS by the workflow or by Argo CD / Flux), release on merge to `production` (promote, deploy production through a pull request in the manifests repository).
- **`skip` input** on every language workflow (lint, unit-test, integration-test, static-analysis, vuln-scan) replaces the `integration-test` boolean. Unknown names fail the run.
- **`deploy/manifests`** (new action, fails closed: only an empty diff counts as "nothing to deploy"): sets `images[]` (newName / newTag / digest) in an overlay with yq. A new tag without a digest drops an old digest, which would otherwise win. `mode: push` retries on a rejected push by redoing the edit on the new head; `mode: pr` force-pushes `ci-steps/deploy/<overlay>/<tag>` and opens a pull request, reusing an open one on re-runs. Auth uses an `extraheader` from the environment, as actions/checkout does.
- **`release/docker-promote`** (new action) and the `tree-<git tree>` tag `release/docker` now pushes: production finds the image built from its exact content. A tree survives merge, squash and fast-forward; a commit only on the release branch doesn't, so the promotion fails instead of shipping an untested image. `docker buildx imagetools create` with one source keeps the digest; the action checks this after tagging. Promotion first verifies the cosign keyless signature (issuer GitHub, workflow repository = this repo, workflow ref = `refs/heads/main`); `verify: false` is the explicit opt-out. Tested fail-closed on an unsigned image; the signed path needs Sigstore and runs only on GitHub.
- **`deploy.yml`** (one environment: update the manifests, optional apply to EKS, GitHub App or token for the manifests repo) and **`promote.yml`** (production: version, promote, GitHub release). `docker.yml` gained `github-release` (off for CD pushes from main) and `aws-role` / `aws-region` for ECR.
- **Tested under act:** `deploy/manifests` push, idempotent re-run, a lost push race (outside act), PR mode against a mock of GitHub's pulls API (including the 422 re-run path), path escape refused; `deploy.yml` end to end; promotion against a local registry (digest unchanged, unknown tree fails); `skip` on the Ruby golden workflow.
- **Not tested:** ECR and EKS (no AWS here; `auth/kubernetes method: eks` and `auth/registry` for ECR are untested against AWS), the GitHub App token step, PR mode against real GitHub, `promote.yml` as a whole (its steps are tested individually).

**Entry points (2026-12-17):** `ci.yml` (pull requests: `language` picks the language workflow, `docker: true` adds the image chain after it), `cd.yml` (main: `docker.yml` push, then `deploy.yml` for dev, then staging) and `release.yml` (production: `promote.yml`, then `deploy.yml` with a manifests pull request). A `uses:` can't be an expression, so `ci.yml` has one conditional job per language. This repo's own release workflow moved to `self-release.yml`. The promotion signature now carries the source tree (`cosign sign -a tree=…`, verified with `-a tree=<HEAD tree>`), so a moved `tree-*` tag can't roll production back to an older signed image; the signer identity defaults to this repository's workflows or ci-steps' `docker.yml`. The conventions check validates job-level calls to these workflows too (inputs and secrets declared, required ones set). `ci.yml` runs end to end under act, once per language (`test/workflows/golden.yml`, outside `.github/workflows` because GitHub resolves its nested `@v1` calls at parse time and rejected `self-test.yml` before a `v1` tag existed; copyable callers in `examples/`); `cd.yml` and `release.yml` only statically (they need a registry with keyless signing and AWS).

## 12. Risks and gotchas

- **No `post:` in composite actions.** Cleanup is the caller's job (`auth/cleanup` with `if: always()`). Document this in every auth action's README.
- **OIDC `sub` claim format.** Customizing it (`gh api repos/.../actions/oidc/customization/sub`) changes what trust policies must match. Pick one format org-wide early.
- **OpenBao compatibility.** Resolved in phase 1: `auth/vault` calls the shared HTTP API directly. `test/auth.sh` passes against OpenBao 2.6/2.7 and Vault 2.2, and CI runs it against both on every PR.
- **React Native iOS** needs macOS runners (about 10× the cost). Make them opt-in.
- **Terraform integration tests** need a sandbox cloud account plus `auth/<cloud>` and must destroy after the run. Add a scheduled reaper job for leaks.
- **Static analysis vs. vuln scan.** Static analysis = code issues (SAST). Vuln scan = dependencies, images, IaC config and secrets. Hold that line or the stages blur.
- **Private repo access.** If `ci-steps` is private/internal, enable *Settings → Actions → Access* for other repos.

## 13. Open questions

1. Is the repo public, or internal/private?
2. Which deploy targets? (k8s, ECS, Azure App Service, Cloud Run, Fly, bare VMs…)
3. Will monorepos mix languages? (This decides how heavily to lean on `working-directory` and path filters.)
4. Free scanners only, or do you already have Snyk / Sonar / Aikido?
5. Which secrets manager is primary: Vault, OpenBao, or a cloud one (AWS SM, Azure Key Vault, GCP SM)?
6. Which IdP is used for SSO: Entra ID, Okta, Keycloak, Authentik, or other?

**Notifications and two modes (2026-12-18):** `notify/webhook` posts a run's outcome to Slack (Mattermost, Rocket.Chat), Teams (Workflows webhooks, Adaptive Card), Google Chat, Discord or any JSON endpoint; the app comes from the webhook host or a `kind=` prefix, a failed post only warns. Every workflow that releases or deploys ends with a `notify` job (secret `notify-webhooks`, `notify-on: always | failure | never`); `cd.yml` turns off the nested `docker.yml` one so a deploy posts once. `examples/` now shows both modes per language: package (`<language>/ci.yml` + `release.yml`) and image (`image/ci.yml`, `cd.yml`, `release.yml`). The self-test's CodeQL job runs only where code scanning exists (public repository, or variable `CODE_SCANNING=true`); the other errors in the first GitHub run were the self-test's expected failures (`continue-on-error` steps that must fail).

**Monorepo, build secrets, GCE VMs (2026-12-18):** GitVersion 7 needs its v7 config layout (`calculation:`); `examples/GitVersion.yml` was v6 and is fixed (checked with `gitversion config validate`). Workflows take `version-config` and `tag-prefix`; `ignore.paths` with a negative lookahead (`^(?!/?services/api/)`) makes a project's version move only with its own commits (self-test: api 1.0.0 stays after a web commit, 1.0.1 after an api one). `docker.yml` takes `build-args` and `build-secrets` (GCP Secret Manager → BuildKit secrets, release job only; pull-request builds get empty files). `deploy/gce` + `deploy-gce.yml` + `deploy/gce/agent`: GCE deploys without SSH through instance metadata and guest attributes; the deploy ID includes the image digest (found by the test: run-scoped IDs let a second deploy in one run accept the first one's report). First user: admin_dashboard_v2 (Vite, per-environment images, nonprod VM running development + stage, prod VM).

**GCP per the 1pass target architecture, Terraform cost (2026-12-18):** The 1pass design (gcp-target.drawio + infra repo) uses Workload Identity locked to the org's numeric owner id, service accounts bound to `repo:<org>/<repo>:environment:<env>`, and deploys over IAP SSH with OS Login (`compute.osAdminLogin` on listed VMs only, no setMetadata). Added `auth/gcp-ssh` (OS Login key with ttl, host keys from guest attributes, IAP ProxyCommand ssh config; cleanup removes key and include) and `deploy/gce` `method: iap-ssh` (pipes the agent in one-shot mode over ssh with sudo). Tested with an sshd container as the VM and a gcloud stub for OS Login, host keys and the tunnel. `cost/terraform` + `terraform-cost.yml`: Infracost base vs head from HCL, one PR comment, `fail-above`; a separate workflow because of `pull-requests: write`. Only the no-key and non-PR paths are tested: running the Infracost binary needs an API key, and it was not run on the development machine.

**Immutable tags, fixed (2026-12-20):** the first `immutable-tags` pushed only the exact version, which dropped `tree-*` and broke promotion. Now only the moving tags (`1.2`, `1`, `latest`) are skipped, in `release/docker` and `release/docker-promote`; `cd.yml`, `release.yml` and `promote.yml` pass the input through. A `tree-*` that already exists (same content built again, e.g. after a revert) stays on the first image, which promotion then finds. Self-test: a second same-tree build leaves `tree-*` alone and an immutable promotion adds only `4.0.0`. Known ceiling: re-running an image job that already pushed fails on its existing version tag.

**First live run, zoro16/ci-steps-sandbox (2026-12-20):** `ci.yml` (image only), `cd.yml` (ghcr.io, cosign keyless, dev + staging overlays pushed to `ci-steps-sandbox-manifests` with a fine-grained token) and `release.yml` (signature verified against main and the tree, same digest promoted, GitHub release, production overlay as a pull request; an empty `promote-environment` is accepted) all pass on GitHub. Found: `examples/GitVersion.yml` gave production `0.0.0-1` (no increment, continuous-delivery mode) and its pre-release tag dragged main back to `0.0.0-2`. Fixed with `increment: Patch` + `mode: ContinuousDeployment` (GitVersion 7 calls it `mode`); the version job now runs two releases (fast-forward, merge commit) against the example. A second cycle then ran with the fix: main moved to `0.0.2-1` after `v0.0.1`, and a merge-commit release (same tree) promoted staging's digest as `0.0.2`. Not covered yet: the GitHub App token, chat notifications to a real webhook.

**Helm values and Argo CD (2026-12-20):** `deploy/manifests` also edits Helm values files: an `overlay` ending in `.yaml` that isn't a kustomization is a values file, and `name` is the image map's key path (`image`, `api.image`). It sets `repository`, `tag` and the chart's `digest` key, or `tag@digest` for charts without one; `deploy.yml` refuses `apply: true` for a values file. Self-test covers both chart styles and a name that isn't a key path. Live: the sandbox CD ran it (pinned to `b9a60fa`, before `v1` moved) against a minimal chart in ci-steps-sandbox-manifests. Argo CD 3.6.7 (core install) on local k3s, with a read-only deploy key (removed afterwards), synced all four apps (dev, staging, production overlays and the Helm app) to the commits CD and release wrote, each pinned by digest; production stayed on the promoted `0.0.2` digest. Pods stayed in ImagePullBackOff (private ghcr.io package, no pull secret in the test cluster). Argo needs `ssh://git@ssh.github.com:443/...` where port 22 is blocked. Still open: CD reports success when the commit lands, not when Argo has synced and is healthy.

**Argo CD wait (2026-12-20):** new `deploy/argocd-wait` (curl + jq against Argo CD's REST API, token with `applications, get`), wired into `deploy.yml` (`argocd-application`, `argocd-server`, `argocd-timeout`, secret `argocd-token`), `cd.yml` (dev and staging) and `release.yml` (production, push mode only). Done when the app is Synced and Healthy on this deploy and lists the digest. "This deploy" means it has synced the commit, or ran a sync that finished after the wait began (Argo CD can skip to a newer commit). The first version judged health from `summary.images` alone and failed a good deploy that followed a Degraded one, because old ReplicaSets keep the digest listed and health is the previous deploy's until Argo CD syncs. A real Argo CD 3.6.7 found it. 401/403/404 fail at once. Self-test job `argocd-wait`: k3s, a git daemon and pinned Argo CD (`test/fixtures/argocd/setup.sh`); healthy, Degraded, skip-ahead after a bad deploy, bad token. Flux isn't covered.

**Licences and SBOM (2026-12-21):** licence checks are on by default: `vuln-scan/common` scans `vuln,misconfig,license`, the workflows take `vuln-scanners` (`ci.yml`, `cd.yml`, the language workflows, `docker.yml`), and `vuln-scan/docker` adds a licence pass (`licenses`, `trivyignore`). The image pass is limited to application dependencies (`--pkg-types library`): with OS packages, a stock `python:3.13-slim` gets 318 HIGH findings (GPL coreutils and so on). The source scan only sees licences that lockfiles record (npm) or installed packages carry; Go, Rust, Ruby and Python lockfiles don't, which leaves the image scan as their check. `.trivyignore` with a licence name allows it. SBOM: `release/docker` already pushed an SPDX SBOM and max provenance; the self-test now checks that it's there and that promotion keeps it. Self-test: a GPL npm lockfile and a GPL package in an image must fail, and pass once `.trivyignore` lists the licence.

**Metrics (2026-12-21):** `metrics/dora` + `metrics.yml`: DORA metrics from GitHub deployments (the records `environment:` jobs leave), per environment over a window: successful deployments and per week, median lead time (each commit a success brought, via compare with the previous success, to the success status), change failure rate (failed deploy runs / all finished ones) and median time to restore (first failure of a run to the next success). Run against the sandbox: dev 4 deployed, 1 failed, restored in 1.1 h; production 3. Self-test: a stub deployments API with a fixed scenario (`test/fixtures/dora/api.py`). Unit-test actions copy their output to a log and `lib/test-summary.sh` writes passed / failed / skipped and line coverage to the step summary; `unit-test/go` now runs `-v -coverprofile`. Not done: a coverage gate, trends across runs (each run reports on its own), incidents (GitHub has no record of them).

**Rescans and unfixed CVEs (2026-12-21):** `release/docker-promote` rescans the exact digest after the signature check and before tagging (`scan`, default on, through `promote.yml` and `release.yml`): fixable vulnerabilities at `fail-on` stop the release. `rescan.yml` scans the latest GitHub release's image (or a given tag) on a schedule and notifies on failure. `vuln-scan/docker` pulls an image that isn't in the local daemon. Both scans add a Trivy pass without `--ignore-unfixed` and list the unfixed vulnerabilities at the gate's severities per package with Trivy's status (warning, step summary, `unfixed` output); a stock `python:3.13-slim` has 51 unfixed HIGH and 5 fixable, so the gate alone hid most of them. Table output uses `--show-suppressed` so `.trivyignore` entries stay visible. Self-test: an image with lodash 4.17.4 must not be promoted (and gets no tag), request 2.88.2's never-fixed CVE is counted and doesn't fail, and `rescan.yml` runs under act against a pinned public image.
Two follow-ups from the security review: a registry image is scanned on every platform of its index (a pull fetches only the runner's; self-test: a two-platform image vulnerable on arm64 only is refused), and `vuln-scan/docker` takes `source: registry` (used by the release rescan and `rescan.yml`) so a copy in a self-hosted runner's daemon is never trusted. Released as v1.4.0. Open: k3s v1.37.3 died during startup three times on GitHub runners on 2026-12-20/21 (`argocd-wait` twice, `kubernetes` once; reruns pass). `argocd-wait` now dumps k3s logs and dmesg on failure; next time, read them before changing the k3s flags.
