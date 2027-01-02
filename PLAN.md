# ci-steps — Plan

A library of reusable GitHub Actions **composite actions**. Each action is one CI step. Callers build their own workflows by putting steps in whatever order they need.

**Stages:** auth → version → lint → unit test → integration test → static analysis → vulnerability scan → deploy → release.
**Languages:** Ruby, Node.js, C#, Terraform modules, Rust, Go, Docker, and mobile apps (React Native / Expo, Capacitor, Cordova, native) for Android (Google Play, Huawei AppGallery) and iOS (App Store).
**Forges:** GitHub (on GHES the composite actions only: the standard pipelines use `$/`, which GHES lacks); the composite actions also run on Forgejo / Gitea Actions.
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

Composite actions are the core building block. Optional "standard pipeline" reusable workflows, built from the same actions, come later (phase 5).

---

## 2. Repo layout

As built (2026-12-29): everything in the original layout, and more.

```
ci-steps/
├── auth/{vault,oidc-token,oidc-exchange,command,cleanup,aws,azure,gcp,gcp-ssh,ssh,oci,registry,ldap,kerberos,kubernetes}/
├── version/{.,tag,build-number}/  # GitVersion; the version of a release tag; the store build number of a tree
├── setup/{node,go,rust,ruby,dotnet,terraform,docker,android,ios}/
├── lint/{node,go,rust,ruby,dotnet,terraform,docker,android,workflows}/
├── unit-test/{node,go,rust,ruby,dotnet,terraform,docker,android,ios}/
├── integration-test/{node,go,rust,ruby,dotnet,terraform,docker,android,aws-reaper}/
├── static-analysis/{codeql,node,go,docker}/
├── vuln-scan/{common,node,go,dotnet,docker}/
├── build/{docker,android,ios}/
├── sign/android/
├── release/{github,npm,crate,gem,nuget,goreleaser,docker,docker-promote,google-play,appgallery,app-store}/
├── deploy/{kubernetes,manifests,argocd-wait,flux-wait,gce,terraform,terraform-targets,container}/
├── cost/terraform/  metrics/dora/  notify/webhook/
├── lib/                        # shared scripts: common.sh, run.sh, test-summary.sh, sarif-report.sh, mobile.sh, store.sh, …
├── examples/                   # copyable callers per language, image, monorepo, gce-vm, mobile, forgejo
├── test/                       # conventions, pins, compat, release-tag, stores, forgejo, terraform-stacks, act harness; fixtures/
└── .github/workflows/          # standard pipelines (ci, cd, release, <language>, docker, mobile, …), self-test, self-release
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
6. **Tight OIDC trust conditions.** Match `sub` to `repo:org@id/name@id:environment:prod` (or `ref:refs/heads/main`); older repositories have `repo:org/name:…` (README, "The `sub` claim"). Never use a wildcard for the whole org.

### 4.2 Auth actions

| Action | Mechanism | Built on | Outputs / effect |
|---|---|---|---|
| `auth/aws` | OIDC → `AssumeRoleWithWebIdentity` | `lib/auth.sh` (curl to STS) | AWS env creds, account id and ARN outputs |
| `auth/azure` | OIDC federated credential (Entra ID) | `lib/auth.sh` (`az login --federated-token`) | az CLI session in a job-private config dir, ARM env vars for Terraform |
| `auth/gcp` | Workload Identity Federation | `lib/auth.sh` (curl to Google STS and IAM) | external_account ADC file plus `gcloud` project env |
| `auth/oci` | GitHub OIDC exchanged at an IAM identity domain for a UPST bound to a fresh key, or an API key | ci-steps' own (`curl`, `openssl`) | OCI config outside the workspace, `OCI_CLI_*` and Terraform's `OCI_*`, `~/.oci/config` linked when absent |
| `auth/vault` | Vault **and OpenBao** (API-compatible). Methods: `jwt` (GitHub OIDC, the default), `approle`, `kubernetes`, `ldap`, `userpass`, `cert` (TLS client certificate, built 2026-12-28), `token` | `curl` + `jq` against the HTTP API that both share (no third-party action) | Secrets mapped to masked env vars; token saved for cleanup |
| `auth/oidc-token` | Fetch the GitHub OIDC JWT with a custom `audience` | `actions/github-script` / `ACTIONS_ID_TOKEN_REQUEST_URL` | `token` output for any custom STS |
| `auth/oidc-exchange` | **SSO IdPs.** RFC 8693 token exchange, or `client_credentials` | `curl` + `jq` | Access token from Okta / Entra ID / Keycloak / Auth0 / Dex / Authentik |
| `auth/kerberos` | **Active Directory.** `kinit -kt` with a keytab (base64 input), plus generated `krb5.conf` | `krb5-user` | Kerberos ticket for SQL Server, SMB, WinRM, AD-joined APIs |
| `auth/ldap` | **OpenLDAP / AD.** LDAPS bind to verify the service-account creds, then export them | `ldapsearch` | `LDAP_BIND_DN` / `LDAP_BIND_PASSWORD` env (masked) |
| `auth/registry` | Container registries: GHCR, ECR, ACR, GAR, Docker Hub, Harbor, Quay. Package registries need no login step: each release action signs in itself (trusted publishing, or a token). Private packages for builds: `auth/dependencies` | `docker login`, with the session of `auth/aws`, `auth/azure` or `auth/gcp`; the job token for GHCR | Logged-in docker config |
| `auth/kubernetes` | kubeconfig from cloud (EKS/AKS/GKE), Vault, or a raw input | `azure/k8s-set-context`, cloud CLIs | `KUBECONFIG` |
| `auth/ssh` | Deploy keys or a user key for private git deps; a deploy key named after its repository serves that one only | ci-steps' own (`ssh-agent`, GitHub's host keys from its API) | Loaded agent, pinned `known_hosts`, git URL rewrites |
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

- Runs the GitVersion release binary from `lib/tools.txt` (`version/gitversion.sh`), as `gittools/actions` ran it: same arguments, outputs and env vars.
- Needs the full history (`fetch-depth: 0`). The action fails with a clear message when the clone is shallow.
- Outputs: `semver`, `major-minor-patch`, `full-semver`, `major`, `prerelease-label`, `informational-version`, `sha`, … (GitVersion's values, kebab-case names)
- There is no `apply` input: each release action writes the version where it is used.
- Where the version ends up:

| Language | Applied to |
|---|---|
| Ruby | `lib/**/version.rb` (`release/gem`) |
| Node | `npm version --no-git-tag-version` (`release/npm`) |
| C# | `-p:Version=` (`release/nuget`) |
| React Native | `versionName`/`versionCode` (Android) and `CFBundleShortVersionString`/`CFBundleVersion` (iOS). The build number is the commit count or `github.run_number` |
| Rust | `Cargo.toml` (`release/crate`) |
| Go | Nothing written; GoReleaser injects the tag |
| Terraform module | Nothing written; git tag only |
| Docker | Image tags (`1.2.3`, `1.2`, `1`, `sha-abc123`) and OCI labels `org.opencontainers.image.version` / `.revision` |

---

## 6. Tooling matrix

| | Lint | Unit | Integration | Static analysis | Vuln scan | Release |
|---|---|---|---|---|---|---|
| **Ruby** | rubocop (from the Gemfile) | rspec / minitest | rspec `--tag integration` | CodeQL | Trivy (`vuln-scan/common`) | `gem push` (trusted publishing) |
| **Node** | the project's `lint` script | the project's `test` script | its `test:integration` script | `tsc --noEmit`, CodeQL | npm / pnpm / yarn audit | `npm publish --provenance` (trusted publishing) |
| **C#** | `dotnet format --verify-no-changes` | `dotnet test --filter Category!=Integration` | `--filter Category=Integration` | CodeQL | `dotnet list package --vulnerable --include-transitive` | `dotnet pack` + `nuget push` |
| **Mobile** (React Native / Expo, Capacitor, Cordova, native) | the Node actions + Android Lint (SARIF) | jest / vitest + JVM unit tests + XCTest | emulator + Detox / Maestro / `connectedAndroidTest` (iOS needs macOS, opt-in) | `tsc`, CodeQL | `npm audit`, Trivy | Play Edits API, AppGallery Publishing API, App Store Connect API (no fastlane, no EAS) |
| **Terraform module** | `fmt -check`, `validate` (tflint through `command`) | `terraform test` with mock providers | `terraform test` on `tests/integration` | – | Trivy config | git tag + GitHub release |
| **Rust** | `cargo fmt --check`, `clippy -D warnings` | `cargo test --lib --bins` | `cargo test --test '*'` | CodeQL | Trivy (`vuln-scan/common`) | `cargo publish` (trusted publishing) |
| **Go** | gofmt, `go vet` (golangci-lint through `command`) | `go test -race ./...` | `go test -race -tags=integration ./...` | staticcheck, CodeQL | govulncheck | GoReleaser |
| **Docker** | hadolint | container-structure-test | `docker compose up --wait` + a smoke test | dockle | Trivy | multi-platform push, scan by digest, cosign keyless signing, SBOM + provenance attestations |

All languages also get `vuln-scan/common` (Trivy fs + gitleaks).

### Docker details

- `setup/docker`: QEMU from a pinned `tonistiigi/binfmt`, and a docker-container builder of the job's own on a pinned `moby/buildkit` (Buildx from `lib/tools.txt` if the runner lacks it). GHA layer cache (`cache-from/to: type=gha`) through `docker/build-push-action`.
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

- `deploy/container`: deploy an image, pinned by digest, to ECS / Cloud Run / Container Apps, selected with `platform`, and wait for the new version with all the traffic. Built 2026-12-29.
- `deploy/kubernetes`: `kubectl apply` of manifests or a kustomization, using `auth/kubernetes`. For Helm, run `helm upgrade --install --wait` yourself.
- `deploy/terraform`: `plan` (posted as a PR comment), then `apply` of only the reviewed plan, with a different role. This is for root modules; reusable modules don't deploy. Built 2026-12-27 around the repository's own driver script, see below.
- Mobile apps: the `release/*` store actions and `mobile.yml`, not a deploy action.

`release/github` creates the tag and GitHub release from GitVersion output, with generated notes. The registry-specific release actions (gem, npm, nuget, crate, goreleaser, app-store, docker) run after it.

---

## 8. Example caller workflow

Callers copy from [`examples/`](examples/), which CI lints and runs. The README's [Example](README.md#example) lists steps by hand, for pipelines the standard ones don't fit.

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
- The major tag only moves after `self-test` passes: `self-release.yml` looks up a successful `self-test.yml` run for the commit before moving `v1`.
- No per-action READMEs (phase 3): each `action.yml` description plus the README table is the reference.
- `test/compat.sh` fails CI on a breaking change against the newest `vX.Y.Z` (removed action, input, output or secret; newly required input; changed workflow input type), unless a commit says `+semver: major`.

---

## 11. Phases

**Phase 1 (done, 2026-12-16):** the actions below, plus `test/auth.sh` and `.github/workflows/self-test.yml` / `release.yml` (now `self-release.yml`). Changes from the original plan:
- `auth/vault` calls the HTTP API with curl and jq instead of `hashicorp/vault-action`.
- `vuln-scan/common` runs Trivy and gitleaks from digest-pinned container images, not marketplace actions (`gitleaks-action` needs a paid license for org repos).
- zizmor is not wired into CI yet (wired in 2026-12-23: `lint/workflows`).

| Phase | Scope | Done when |
|---|---|---|
| 1 ✅ | `version`, `vuln-scan/common`, `release/github`, `auth/vault` (+OpenBao), `auth/oidc-token`, `auth/command`, `auth/cleanup`, self-test harness | One real repo uses them |
| 2 ✅ | Full stage set for the **two most-used languages** (Node.js + Docker), plus `auth/registry` and the cloud auth (aws/azure/gcp) you actually use | Two real repos migrated |
| 3 ✅ | Fix the input conventions from phase 2 pain points | Conventions written down and checked in CI |
| 4 ✅ | Remaining languages (mostly copy-and-adapt), Docker, `auth/kerberos`, `auth/ldap`, `auth/oidc-exchange`, `auth/kubernetes` | All matrix cells that apply are filled (mobile native builds: added 2026-12-23) |
| → v1 ✅ | Push; GitHub CI green; one real repo per language family migrated; tag `v1` | Tagged (`v1.0.0` to `v1.14.0`). Met: self-test on GitHub, the sandbox image path (OIDC, cosign). Not met: CodeQL / SARIF upload (private repo, see §13), one real repo per language family |
| 5 ✅ | Optional standard pipelines (reusable workflows) per language | Each tested end to end under act (release as a dry run) |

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
- **Self-reference is `zoro16/ci-steps/<path>@v1`.** A reusable workflow's `github` context belongs to the caller. The only way to find its own repo and SHA is OIDC claims, which would put `id-token: write` back into the build job. Forks rename the reference with one sed (README). *Replaced on 2026-12-30 by `$/<path>`: see "Pinned pipelines" below.*
- **Release actions gained prebuilt-artifact modes:** `release/npm` `package` (a tarball, no lifecycle scripts), `release/gem` `gem`, `release/nuget` `package-dir`, `release/crate` `verify: false`, and `release/github` `dry-run`.
- **`version` `disable-normalization` now defaults to `auto`:** normalization is skipped only when the clone has no remote.
- **Bugs the standard pipeline runs found in `vuln-scan/common`:**
  1. With a subdirectory `working-directory`, the gitleaks history scan mounted a non-repo and silently scanned 0 commits. It now scans the repo history limited to that path and fails if there is no git checkout. A regression test commits and then deletes a fake key.
  2. Trivy reported lockfiles inside installed gems (`vendor/bundle`). Those and `node_modules` are now skipped.
- **Artifact actions are at the latest (upload v7, download v8).** act 0.2.99's artifact server only speaks the v4 protocol (`unknown field "mime_type"`), so `test/act.sh` serves v4's code under the pinned SHAs. Drop that shim when act catches up.
- **`test/act.sh` serves `zoro16/ci-steps@v1`** from a throwaway v1-tagged snapshot of the working tree through act's offline action cache. `--local-repository` makes act clone every action in memory, and codeql-action alone exhausted RAM. After each job it restores the fixture files the job rewrote.
- **The conventions check now covers workflows too:** calls to this repo's actions must name an existing action, pass only declared inputs and set every required one. It caught a misplaced `dry-run` input on its first run.
- **Security review fixes, after the phase 5 commit:**
  - The self-test's standard pipeline jobs run under act only. On GitHub, `zoro16/ci-steps` would resolve to whoever owns that name, with a write token.
  - Release jobs no longer restore caches the ci job could have written: Go module/build cache, Rust cache, Docker GHA layer cache.
  - The subdirectory history scan keeps gitleaks' `--full-history --all`. Without them, a secret added and removed on a merged side branch was missed; proven by the regression test failing with the old options.
  - `vuln-scan/common` now fails when gitleaks logs `ERR`, because gitleaks exits 0 with "no leaks found" when its `git log` fails.
- **Not covered:** the `docker` workflow's release job locally (the same steps are tested in the `docker` job), GoReleaser through the `go` workflow (`git tag` would touch the local repo under act; GoReleaser snapshots are tested in the `go` job), and `environment:` with an empty name. Whether GitHub accepts an empty environment needs the first GitHub run.

**After phase 5 (2026-12-17): CI / CD / release split.** Driven by the common setup: CI on pull requests, CD on merge to `main` (image to ECR, deploy dev then staging by updating a Kustomize overlay in a separate manifests repository, applied to EKS by the workflow or by Argo CD / Flux), release on merge to `production` (promote, deploy production through a pull request in the manifests repository).
- **`skip` input** on every language workflow (lint, unit-test, integration-test, static-analysis, vuln-scan) replaces the `integration-test` boolean. Unknown names fail the run.
- **`deploy/manifests`** (new action, fails closed: only an empty diff counts as "nothing to deploy"): sets `images[]` (newName / newTag / digest) in an overlay with yq. A new tag without a digest drops an old digest, which would otherwise win. `mode: push` retries on a rejected push by redoing the edit on the new head; `mode: pr` force-pushes `ci-steps/deploy/<overlay>/<name>-<tag>` and opens a pull request, reusing an open one on re-runs. Auth uses an `extraheader` from the environment, as actions/checkout does.
- **`release/docker-promote`** (new action) and the `tree-<git tree>` tag `release/docker` now pushes: production finds the image built from its exact content. A tree survives merge, squash and fast-forward; a commit only on the release branch doesn't, so the promotion fails instead of shipping an untested image. `docker buildx imagetools create` with one source keeps the digest; the action checks this after tagging. Promotion first verifies the cosign keyless signature (issuer GitHub, workflow repository = this repo, workflow ref = `refs/heads/main`); `verify: false` is the explicit opt-out. Tested fail-closed on an unsigned image; the signed path needs Sigstore and runs only on GitHub.
- **`deploy.yml`** (one environment: update the manifests, optional apply to EKS, GitHub App or token for the manifests repo) and **`promote.yml`** (production: version, promote, GitHub release). `docker.yml` gained `github-release` (off for CD pushes from main) and `aws-role` / `aws-region` for ECR.
- **Tested under act:** `deploy/manifests` push, idempotent re-run, a lost push race (outside act), PR mode against a mock of GitHub's pulls API (including the 422 re-run path), path escape refused; `deploy.yml` end to end; promotion against a local registry (digest unchanged, unknown tree fails); `skip` on the Ruby standard pipeline.
- **Not tested:** ECR and EKS (no AWS here; `auth/kubernetes method: eks` and `auth/registry` for ECR are untested against AWS), the GitHub App token step, PR mode against real GitHub, `promote.yml` as a whole (its steps are tested individually).

**Entry points (2026-12-17):** `ci.yml` (pull requests: `language` picks the language workflow, `docker: true` adds the image chain after it), `cd.yml` (main: `docker.yml` push, then `deploy.yml` for dev, then staging) and `release.yml` (production: `promote.yml`, then `deploy.yml` with a manifests pull request). A `uses:` can't be an expression, so `ci.yml` has one conditional job per language. This repo's own release workflow moved to `self-release.yml`. The promotion signature now carries the source tree (`cosign sign -a tree=…`, verified with `-a tree=<HEAD tree>`), so a moved `tree-*` tag can't roll production back to an older signed image; the signer identity defaults to this repository's workflows or ci-steps' `docker.yml`. The conventions check validates job-level calls to these workflows too (inputs and secrets declared, required ones set). `ci.yml` runs end to end under act, once per language (`test/workflows/standard.yml`, outside `.github/workflows` because GitHub resolves its nested `@v1` calls at parse time and rejected `self-test.yml` before a `v1` tag existed; copyable callers in `examples/`); `cd.yml` and `release.yml` only statically (they need a registry with keyless signing and AWS).

## 12. Risks and gotchas

- **No `post:` in composite actions.** Cleanup is the caller's job (`auth/cleanup` with `if: always()`). Document this in every auth action's README.
- **OIDC `sub` claim format.** Customizing it (`gh api repos/.../actions/oidc/customization/sub`) changes what trust policies must match. Pick one format org-wide early.
- **OpenBao compatibility.** Resolved in phase 1: `auth/vault` calls the shared HTTP API directly. `test/auth.sh` passes against OpenBao 2.6/2.7 and Vault 2.2, and CI runs it against both on every PR.
- **iOS** needs macOS runners (about 10× the cost). `mobile.yml` builds both platforms by default; `platforms: android` leaves iOS out. The Mac is `runs-on-macos`.
- **Code scanning on private repositories** needs GitHub Code Security (part of GHAS, per active committer), which the team's plan doesn't include. `lib/forge.sh` asks the code scanning API once per action, so CodeQL and uploads are skipped where it's missing. The gates stay, and findings go to the job summary, annotations and a `sarif-*` artifact.
- **Forgejo** resolves `owner/repo@ref` against its own `DEFAULT_ACTIONS_URL`, ignores `permissions:`, has no code scanning or environments, and refuses `actions/upload-artifact` v4+. Only the composite actions are supported there.
- **Terraform integration tests** need a sandbox cloud account plus `auth/<cloud>` and must destroy after the run. A cancelled run leaks: `integration-test/aws-reaper` (2026-12-29) sweeps an AWS sandbox on a schedule. GCP and Azure sandboxes have no reaper yet.
- **Static analysis vs. vuln scan.** Static analysis = code issues (SAST). Vuln scan = dependencies, images, IaC config and secrets. Hold that line or the stages blur.
- **Private repo access.** If `ci-steps` is private/internal, enable *Settings → Actions → Access* for other repos.

## 13. Open questions

1. ~~Is the repo public, or internal/private?~~ Private, and the GitHub plan has no Code Security (answered 2026-12-23): the actions detect that and skip CodeQL and SARIF uploads.
2. Which deploy targets? (k8s, ECS, Azure App Service, Cloud Run, Fly, bare VMs…)
3. Will monorepos mix languages? (This decides how heavily to lean on `working-directory` and path filters.)
4. Free scanners only, or do you already have Snyk / Sonar / Aikido?
5. Which secrets manager is primary: Vault, OpenBao, or a cloud one (AWS SM, Azure Key Vault, GCP SM)?
6. Which IdP is used for SSO: Entra ID, Okta, Keycloak, Authentik, or other?
7. ~~A self-hosted SAST in place of CodeQL, since code scanning isn't paid for: Opengrep (Semgrep CE fork) was proposed; the team isn't sure about its quality or language coverage.~~ Decided 2026-12-28: Opengrep won't be used or supported, and nothing will be built for it. The assessment that preceded the decision, from 2026-12-23:
   - **Engine:** active (v2.2.0 on 2026-12-16, about every 11 days in 2026) and LGPL-2.1. It has cross-function taint within a file, and cross-file taint since 2.0, opt-in per rule. Binaries are signed with cosign, with no checksum file and no official image. Three maintainers write nearly all commits.
   - **Rules are the weak link.** Opengrep's own rules repo is an archived 2024 snapshot. The maintained semgrep-rules are licensed for internal use only: fine in private CI, but never vendor them into a public or shared repository. `--config auto` and `p/...` fetch from semgrep.dev, so pin a rules snapshot instead.
   - **Security rules per language (semgrep-rules):** JS/TS about 205, Ruby 91, Go 85, Java 128 (only 2 for Android), C# 44, Kotlin 18, Rust 11, Swift 4, and Objective-C none, since it isn't parsed. Terraform and Dockerfile are already covered by Trivy, and workflows by zizmor.
   - **If built:** `static-analysis/opengrep` with a pinned binary and rules, `--no-suppress-errors` (it fails open otherwise), and findings through `lib/sarif-report.sh`. Report-only at first, to measure false positives. For mobile code, mobsfscan (LGPL-3.0, Java, Kotlin, Swift, ObjC) is the complement. Never install `opengrep` from PyPI: that name is a known malicious package (MAL-2025-2981).
8. ~~Production trigger per repository: a release tag on `main` or a `production` branch?~~ A tag on `main` (answered 2026-12-23): the team moves to GitHub Flow. The production branch keeps working for repositories that haven't moved.
9. Mobile: the app is tpos, a tablet point-of-sale app in React Native (answered 2026-12-23; not Expo, as first assumed). Does it ship through the public store listings, or to managed tablets (managed Google Play private app, an MDM, a POS vendor's store)? Does it use Expo at all? Is Play App Signing on (AAB uploads to AppGallery need AppGallery's signing too)?
10. Forgejo: which version and runner, and will the admin set `DEFAULT_ACTIONS_URL = https://github.com` or mirror the actions?

**Notifications and two modes (2026-12-18):** `notify/webhook` posts a run's outcome to Slack (Mattermost, Rocket.Chat), Teams (Workflows webhooks, Adaptive Card), Google Chat, Discord or any JSON endpoint; the app comes from the webhook host or a `kind=` prefix, a failed post only warns. Every workflow that releases or deploys ends with a `notify` job (secret `notify-webhooks`, `notify-on: always | failure | never`); `cd.yml` turns off the nested `docker.yml` one so a deploy posts once. `examples/` now shows both modes per language: package (`<language>/ci.yml` + `release.yml`) and image (`image/ci.yml`, `cd.yml`, `release.yml`). The self-test's CodeQL job runs only where code scanning exists (public repository, or variable `CODE_SCANNING=true`); the other errors in the first GitHub run were the self-test's expected failures (`continue-on-error` steps that must fail).

**Monorepo, build secrets, GCE VMs (2026-12-18):** GitVersion 7 needs its v7 config layout (`calculation:`); `examples/GitVersion.yml` was v6 and is fixed (checked with `gitversion config validate`). Workflows take `version-config` and `tag-prefix`; `ignore.paths` with a negative lookahead (`^(?!/?services/api/)`) makes a project's version move only with its own commits (self-test: api 1.0.0 stays after a web commit, 1.0.1 after an api one). `docker.yml` takes `build-args` and `build-secrets` (GCP Secret Manager → BuildKit secrets, release job only; pull-request builds get empty files). `deploy/gce` + `deploy-gce.yml` + `deploy/gce/agent`: GCE deploys without SSH through instance metadata and guest attributes; the deploy ID includes the image digest (found by the test: run-scoped IDs let a second deploy in one run accept the first one's report). First user: admin_dashboard_v2 (Vite, per-environment images, nonprod VM running development + stage, prod VM).

**GCP: Workload Identity, IAP SSH deploys, Terraform cost (2026-12-18):** For a GCP setup with Workload Identity locked to the organisation's numeric owner id, service accounts bound to `repo:<org>/<repo>:environment:<env>`, and deploys over IAP SSH with OS Login (`compute.osAdminLogin` on listed VMs only, no setMetadata). Added `auth/gcp-ssh` (OS Login key with ttl, host keys from guest attributes, IAP ProxyCommand ssh config; cleanup removes key and include) and `deploy/gce` `method: iap-ssh` (pipes the agent in one-shot mode over ssh with sudo). Tested with an sshd container as the VM and a gcloud stub for OS Login, host keys and the tunnel. `cost/terraform` + `terraform-cost.yml`: Infracost base vs head from HCL, one PR comment, `fail-above`; a separate workflow because of `pull-requests: write`. Only the no-key and non-PR paths are tested: running the Infracost binary needs an API key, and it was not run on the development machine.

**Immutable tags, fixed (2026-12-20):** the first `immutable-tags` pushed only the exact version, which dropped `tree-*` and broke promotion. Now only the moving tags (`1.2`, `1`, `latest`) are skipped, in `release/docker` and `release/docker-promote`; `cd.yml`, `release.yml` and `promote.yml` pass the input through. A `tree-*` that already exists (same content built again, e.g. after a revert) stays on the first image, which promotion then finds. Self-test: a second same-tree build leaves `tree-*` alone and an immutable promotion adds only `4.0.0`. Known ceiling: re-running an image job that already pushed fails on its existing version tag.

**First live run, zoro16/ci-steps-sandbox (2026-12-20):** `ci.yml` (image only), `cd.yml` (ghcr.io, cosign keyless, dev + staging overlays pushed to `ci-steps-sandbox-manifests` with a fine-grained token) and `release.yml` (signature verified against main and the tree, same digest promoted, GitHub release, production overlay as a pull request; an empty `promote-environment` is accepted) all pass on GitHub. Found: `examples/GitVersion.yml` gave production `0.0.0-1` (no increment, continuous-delivery mode) and its pre-release tag dragged main back to `0.0.0-2`. Fixed with `increment: Patch` + `mode: ContinuousDeployment` (GitVersion 7 calls it `mode`); the version job now runs two releases (fast-forward, merge commit) against the example. A second cycle then ran with the fix: main moved to `0.0.2-1` after `v0.0.1`, and a merge-commit release (same tree) promoted staging's digest as `0.0.2`. Not covered yet: the GitHub App token, chat notifications to a real webhook.

**Helm values and Argo CD (2026-12-20):** `deploy/manifests` also edits Helm values files: an `overlay` ending in `.yaml` that isn't a kustomization is a values file, and `name` is the image map's key path (`image`, `api.image`). It sets `repository`, `tag` and the chart's `digest` key, or `tag@digest` for charts without one; `deploy.yml` refuses `apply: true` for a values file. Self-test covers both chart styles and a name that isn't a key path. Live: the sandbox CD ran it (pinned to `b9a60fa`, before `v1` moved) against a minimal chart in ci-steps-sandbox-manifests. Argo CD 3.6.7 (core install) on local k3s, with a read-only deploy key (removed afterwards), synced all four apps (dev, staging, production overlays and the Helm app) to the commits CD and release wrote, each pinned by digest; production stayed on the promoted `0.0.2` digest. Pods stayed in ImagePullBackOff (private ghcr.io package, no pull secret in the test cluster). Argo needs `ssh://git@ssh.github.com:443/...` where port 22 is blocked. Still open: CD reports success when the commit lands, not when Argo has synced and is healthy.

**Argo CD wait (2026-12-20):** new `deploy/argocd-wait` (curl + jq against Argo CD's REST API, token with `applications, get`), wired into `deploy.yml` (`argocd-application`, `argocd-server`, `argocd-timeout`, secret `argocd-token`), `cd.yml` (dev and staging) and `release.yml` (production, push mode only). Done when the app is Synced and Healthy on this deploy and lists the digest. "This deploy" means it has synced the commit, or ran a sync that finished after the wait began (Argo CD can skip to a newer commit). The first version judged health from `summary.images` alone and failed a good deploy that followed a Degraded one, because old ReplicaSets keep the digest listed and health is the previous deploy's until Argo CD syncs. A real Argo CD 3.6.7 found it. 401/403/404 fail at once. Self-test job `argocd-wait`: k3s, a git daemon and pinned Argo CD (`test/fixtures/argocd/setup.sh`); healthy, Degraded, skip-ahead after a bad deploy, bad token. Flux isn't covered.

**Licences and SBOM (2026-12-21):** licence checks are on by default: `vuln-scan/common` scans `vuln,misconfig,license`, the workflows take `vuln-scanners` (`ci.yml`, `cd.yml`, the language workflows, `docker.yml`), and `vuln-scan/docker` adds a licence pass (`licenses`, `trivyignore`). The image pass is limited to application dependencies (`--pkg-types library`): with OS packages, a stock `python:3.13-slim` gets 318 HIGH findings (GPL coreutils and so on). The source scan only sees licences that lockfiles record (npm) or installed packages carry; Go, Rust, Ruby and Python lockfiles don't, which leaves the image scan as their check. `.trivyignore` with a licence name allows it. SBOM: `release/docker` already pushed an SPDX SBOM and max provenance; the self-test now checks that it's there and that promotion keeps it. Self-test: a GPL npm lockfile and a GPL package in an image must fail, and pass once `.trivyignore` lists the licence.

**Metrics (2026-12-21):** `metrics/dora` + `metrics.yml`: DORA metrics from GitHub deployments (the records `environment:` jobs leave), per environment over a window: successful deployments and per week, median lead time (each commit a success brought, via compare with the previous success, to the success status), change failure rate (failed deploy runs / all finished ones) and median time to restore (first failure of a run to the next success). Run against the sandbox: dev 4 deployed, 1 failed, restored in 1.1 h; production 3. Self-test: a stub deployments API with a fixed scenario (`test/fixtures/dora/api.py`). Unit-test actions copy their output to a log and `lib/test-summary.sh` writes passed / failed / skipped and line coverage to the step summary; `unit-test/go` now runs `-v -coverprofile`. Not done: a coverage gate, trends across runs (each run reports on its own), incidents (GitHub has no record of them).

**Rescans and unfixed CVEs (2026-12-21):** `release/docker-promote` rescans the exact digest after the signature check and before tagging (`scan`, default on, through `promote.yml` and `release.yml`): fixable vulnerabilities at `fail-on` stop the release. `rescan.yml` scans the latest GitHub release's image (or a given tag) on a schedule and notifies on failure. `vuln-scan/docker` pulls an image that isn't in the local daemon. Both scans add a Trivy pass without `--ignore-unfixed` and list the unfixed vulnerabilities at the gate's severities per package with Trivy's status (warning, step summary, `unfixed` output); a stock `python:3.13-slim` has 51 unfixed HIGH and 5 fixable, so the gate alone hid most of them. Table output uses `--show-suppressed` so `.trivyignore` entries stay visible. Self-test: an image with lodash 4.17.4 must not be promoted (and gets no tag), request 2.88.2's never-fixed CVE is counted and doesn't fail, and `rescan.yml` runs under act against a pinned public image.
Two follow-ups from the security review: a registry image is scanned on every platform of its index (a pull fetches only the runner's; self-test: a two-platform image vulnerable on arm64 only is refused), and `vuln-scan/docker` takes `source: registry` (used by the release rescan and `rescan.yml`) so a copy in a self-hosted runner's daemon is never trusted. Released as v1.4.0. Open: k3s v1.37.3 died during startup three times on GitHub runners on 2026-12-20/21 (`argocd-wait` twice, `kubernetes` once; reruns pass). `argocd-wait` now dumps k3s logs and dmesg on failure; next time, read them before changing the k3s flags.

**Gap fixes (2026-12-23):**
- **The image is scanned before it is tagged.** `release/docker` pushes by digest and scans that digest with `vuln-scan/docker` (`source: registry`). Only then does it add the tags and sign, so a vulnerable build leaves no tag behind (self-test `push-vulnerable`).
- **The major tag needs a green self-test.** `self-release.yml` (`actions: read`) moves `v1` only to a commit with a passing `self-test.yml` run.
- **`test/compat.sh`** compares every action and workflow with the newest release and fails on a breaking change.
- **Pin updates:** `.github/dependabot.yml` bumps the actions (SHA and comment together, 7-day cooldown); `renovate.json` bumps the images pinned by digest inside scripts.
- **macOS:** `auth/cleanup` uses `grep -vxF` instead of GNU `sed -i`. `lib/common.sh` gained `sha256_check` (sha256sum, or shasum) and `export_var` (a random heredoc delimiter; reserved names refused).
- **Callers' workflows are checked.** New `lint/workflows`: actionlint plus zizmor (`fail-on: medium`; pin policy in `.github/zizmor.yml`), over `.github` and `.forgejo` workflows and every `action.yml`. `ci.yml` runs it (`workflow-lint`), and every calling job in `ci.yml`, `cd.yml` and `release.yml` declares explicit permissions.
- **A release tag on `main`** can replace the production branch in `promote.yml`, `release.yml` and `mobile-release.yml`. `test/release-tag.sh` checks the handling and that the workflows share it.
- **Scanner results without code scanning.** `lib/sarif-report.sh` writes a table to the summary and annotations from any SARIF. With `codeql: false` the language workflows keep a `sarif-<language>` artifact.
- **The k3s jobs dump their logs on failure.**

**Mobile (2026-12-23):** for React Native (the team's tablet POS app, tpos), Expo, Capacitor, Cordova and native apps, published to Google Play, Huawei AppGallery and the App Store. The plan was fastlane or EAS; built instead:
- **Store APIs called directly** with curl, jq and openssl (`lib/store.sh`): no Ruby, no Apple ID and no EAS account, and uploads to Play and App Store Connect work from Linux.
  - Play: the Edits API with a service-account RS256 JWT.
  - App Store Connect: an ES256 JWT (DER signature converted to R||S), the Build Uploads API, review submissions.
  - AppGallery: the Publishing API v2 (OBS upload, polling compile status, retrying submit while it still processes).
- **Versions without touching project files.**
  - Android: a Gradle init script (`build/android/ci-steps.gradle`) sets versionCode and versionName on every variant output through `androidComponents.onVariants`.
  - iOS: build settings plus PlistBuddy where Info.plist has literal values.
  - versionName is the X.Y.Z of the semver. The build number is the commit count plus an offset, and `version/build-number` finds it again for a release tag through the commit on `main` with the same tree.
- **Signing.**
  - Android signs in its own job with no checkout (`sign/android`; jarsigner for AABs, zipalign `-P 16` and apksigner for APKs), so build scripts never see the keystore.
  - iOS has to sign inside the build job. It uses a temporary keychain that an `always()` step deletes.
- **Standard pipelines.** `mobile.yml` covers CI and CD: tester uploads on `main`. `mobile-release.yml` promotes on a tag: Play moves the versionCode to production, App Store submits the TestFlight build, and AppGallery uploads the signed artifact CD kept for that commit, found by `head_sha`.
- **Framework detection** in `lib/mobile.sh`: Expo runs `expo prebuild --no-install` when `android/` or `ios/` is missing. Flutter is detected, but there are no Flutter lint or test actions, since the team doesn't use Flutter.
- **The Android CLI collects metrics.** cmdline-tools 24.0's `sdkmanager` is a shim for the new Android CLI, which downloads into `~/.android` and spools metrics. `setup/android` calls it with `--no-metrics`.
- **Tested:**
  - Locally, the fixture app (`test/fixtures/android`, AGP 9.2.1, Gradle 9.9.4 wrapper with checksums): versionCode, versionName, signing, wrong keys, a 16 KB-aligned APK, lint SARIF and a failing unit test. AGP 8.13.2 with Gradle 8.14.4 also passed (local only).
  - `test/stores.sh`: 21 checks against `test/fixtures/stores/stub.py`, which verifies JWT signatures and keeps state: duplicate versionCode, multipart upload, processing polls, AppGallery's "still processing", a bad key. They pass on bash 5 and on macOS's bash 3.2.
- **Not run:** `build/ios`, `unit-test/ios`, `integration-test/android` and the real store APIs. The self-test's `ios-scripts` job runs `setup/ios` and the store scripts on macOS, but builds no app.

**Forgejo (2026-12-23):**
- **Detection:** `forge` in `lib/common.sh` (`FORGEJO_*` / `GITEA_ACTIONS`; GHES counts as GitHub).
- **jq** 1.8.2 is downloaded and checksum-verified when missing, as in the default `node:*-bookworm` runner image.
- **`release/github`** moved into `release.sh`. On Forgejo it calls the API: releases by tag, create with `target_commitish`, assets uploaded through a fixed-name link so `;` and `"` in file names are safe.
- **No code scanning there:** CodeQL and SARIF uploads are gated on `forge == github` through `lib/forge.sh`, and findings fall back to the summary and annotations.
- **Other actions:**
  - `deploy/manifests` finds an existing pull request by `head.ref`.
  - `lint/workflows` accepts actions named by URL in `.forgejo` files.
  - `cost/terraform` skips the PR comment with a warning (Infracost has no Forgejo support).
  - `metrics/dora` fails clearly, because Forgejo has no deployments API.
  - The OIDC error message names `enable-openid-connect`.
- **The reusable workflows stay GitHub-only:** artifacts v4+, environments, `permissions:`, code scanning, and Forgejo's single-job handling of cross-instance reusable workflows. `examples/forgejo/` wires the mobile stages from the actions, with code.forgejo.org's artifact actions pinned by SHA. `test/conventions.sh` and `test/pins.sh` accept pinned `https://` uses there.
- **Tested:** `test/forgejo.sh`, with a stub of the releases API, forge detection, a wrong token, a re-run and the jq download. Nothing has run on a real Forgejo instance.

**Still open (2026-12-23):**
- **Never run:** the iOS build and tests and the emulator. Add a GitHub-only emulator job to the self-test, and an Xcode fixture app, once they have passed on a real app; until then they would only add flaky failures that block `self-release`.
- **Not verified against real services:** the store APIs, CodeQL and SARIF upload on GitHub, the cloud logins, trusted publishing, the GitHub App token and chat webhooks.
- **Portability:** `release/crate` and `release/gem` still use GNU-only `sed -i`. (Fixed 2026-12-27.)
- **Self-test lint:** 13 old SC2336/SC2337 warnings in `self-test.yml`.
- **Missing must-fail tests:** the rust, ruby, dotnet and terraform lint gates, hadolint and dockle.
- **Not built:** `auth/ssh`, `auth/oci`, `deploy/container`, the Vault certificate method, and the reaper for Terraform sandboxes. (`deploy/terraform`: built 2026-12-27; the rest built 2026-12-28 and 2026-12-29, see the log entry "The not-built items".)
- **Decided (2026-12-28):** Opengrep won't be used or supported (§13, question 7).

**Decisions applied (2026-12-23):**
- **GitHub Flow.** Releases come from a tag on `main`. The new `version/tag` action holds the check that a tag is `<tag-prefix><semver>` on a commit of `main`; it replaces the inline copies in `promote.yml` and `mobile-release.yml`, and the six language workflows take a tag's version from it, running GitVersion only on branches.
  - Every `release.yml` under `examples/` triggers on `v*` tags, and the monorepo example on `api/v*`, since path filters don't apply to tag pushes.
  - `examples/GitVersion.yml` is only for repositories still on a production branch.
  - `test/release-tag.sh` runs `version/tag` against a scratch repository: a tag on `main`, an annotated tag, a prefix, a tag only on a branch, a non-semver and a non-tag push. It also checks that all eight release workflows use the action.
- **No code scanning.** `lib/forge.sh` outputs `code-scanning`, from `GET /repos/{repo}/code-scanning/analyses`: 200 or 404 means available (404 is a repository with nothing uploaded yet); anything else, unreachable included, means not.
  - The SARIF uploads, CodeQL in `static-analysis/{node,go}`, and `static-analysis/codeql` follow it.
  - The standard pipelines keep the `sarif-*` artifact on every run.
  - `test/forgejo.sh` covers public, never-uploaded, private-without-Code-Security, unasked, Forgejo and unreachable.
- **tpos is a tablet POS app in React Native,** not Expo. Expo support stays, but bare React Native is the path that matters.

**Terraform stacks (2026-12-27):** for a repository of root modules applied per environment, whose own driver script (`scripts/tf`) knows the targets, their state and their CI settings. Such a driver already finds the affected targets (through local modules too) and fingerprints each plan, so ci-steps runs the pipeline around it instead of replacing it. Two constraints shaped it: a pull request's plan runs the pull request's code, so it must not get the role that applies; and private repositories have no approval before a job without GitHub Enterprise.
- **`deploy/terraform-targets`:** the command and targets of a run from the event. Pull request: fmt, `check`, `validate`, the targets to plan. Push to `main`: the targets the driver allows after a merge, plus a list of those waiting for a manual apply. workflow_dispatch: one target to plan or apply, or drift. Schedule: drift. It fills in a runner and region for every target, and refuses `pull_request_target`.
- **`deploy/terraform`:** one target. Plans and drift checks run with `-lock=false` and `plan-role`; apply runs under the lock with `apply-role`, and only with a plan id: the given one, or `reviewed`.
- **Two roles, made sure of three ways.** `plan-role` and `apply-role` must be different roles: the same account and name, ignoring case and path, counts as the same role. apply runs only on `apply-ref`, never for a pull request. Every run that can't apply asks STS for the apply role with its own OIDC token (AssumeRoleWithWebIdentity needs no credentials), and fails if it gets it. The workflow can't be the boundary, since a pull request runs its own copy of the workflow files; the trust policies are, and that check tests them on every pull request.
- **`reviewed`:** the pushed commit is a pull request's merge; someone with write access who didn't open it, or write or push any of its commits, approved its last commit; nobody's latest review asks for changes; and this bot's plan comment for the target is of that commit. The comment's first line records the commit and the plan id. The driver then plans again and applies only if the id matches.
- **The base branch's driver on pull requests,** so a pull request can't change the script that writes the plan ids and comments (`driver-from-pr: true` opts out). `tf-vars` accepts only `TF_VAR_*` names and reaches only the driver. The AWS credentials are blanked after each target.
- **`terraform-stacks.yml`:** check → lint, vuln-scan (pull requests) and plan or apply per target on the runner the driver names → result (the one required check) → notify (applies per `notify-on`, failed drift checks).
- **Shared:** `install_kubectl` moved from `auth/kubernetes` into `lib/common.sh`, and now validates the version.
- **Tested:** `test/terraform-stacks.sh` runs 57 checks against a stub driver and stubs of the GitHub API, OIDC and STS. Removing any of the checks above makes at least one test fail (mutation check, run locally). Locally only, against a real `scripts/tf` driver with a stub `terraform`: targets from a real change, the plan id flow, the right id applied, another id refused with no `terraform apply`. Not run: a real AWS sign-in, and the workflow on GitHub.
- **Open, per caller:** where the providers assume one role per account and the backend one state role, a plan role with a different name still reaches the roles that apply. The driver has to pick read-only roles for plans, and AWS needs the plan role, read-only roles for it to assume, and trust policies (README "Terraform stacks").

**Own actions (2026-12-27):** ci-steps calls third-party actions only where a script can't do their job. Dependabot keeps pins fresh but doesn't make an action's code trustworthy, and an action runs with the job's token and OIDC.
- **Allowlist:** `.github/allowed-actions.txt` (14 actions: GitHub's own, Forgejo's artifact actions, `docker/build-push-action`, `ruby/setup-ruby`) and `test/allowed-actions.sh`, which fails on anything else and on stale entries.
  - `build-push-action` stays because the gha cache needs `ACTIONS_RUNTIME_TOKEN`, which the runner gives JavaScript actions only.
  - `setup-ruby` stays for its prebuilt Rubies, tied to each runner image.
- **Logins on `lib/auth.sh`**, replacing configure-aws-credentials, azure/login, google-github-actions/auth and get-gke-credentials, NuGet/login, configure-rubygems-credentials and crates-io-auth-action.
  - One request helper: https only, retries on 000/429/5xx, and errors that name the token's claims.
  - The provider-specific exchanges are small functions; `deploy/terraform`'s canary uses the same `aws_assume_role`.
  - `test/logins.sh` (25 checks) runs every login against `test/fixtures/auth/stub.py`.
- **One tool installer:** `lib/tools.txt` (12 tools, 47 sums) and `tool_download`/`tool_fetch`/`tool_install`. They replace cosign-installer, gittools, goreleaser-action, setup-buildx's download and the ad-hoc fetches of Terraform, kubectl, Infracost, container-structure-test, rustup-init, bundletool and the Android command-line tools.
  - `test/tools.sh` checks each pin against the vendor's published checksums.
  - Ranges (`7.x`, `~> v2`, `latest`) still work: they take the newest pinned version.
- **Rust cache:** `setup/rust/cache-key.sh` and `actions/cache`, in place of Swatinem/rust-cache. The key is the toolchain, `CARGO*`/`RUST*` env, `Cargo.lock` and the month. There's no post-step pruning, so the cache restarts monthly.
- **Portable bash:** scripts need bash 3.2 and POSIX tool options. `test/portable.sh` checks it, and the self-test runs the script tests on bash 3.2 in Alpine and on macOS. The GNU `sed -i` in `release/crate` and `release/gem` is gone (`rewrite`).
- **Behaviour changes:**
  - `version` no longer installs .NET as a side effect.
  - A GitVersion or GoReleaser range resolves to the pinned version, not upstream's newest.
  - `setup/docker` sets `BUILDX_BUILDER`. Because composite actions have no post step, it doesn't remove its builder at job end; a later run removes ci-steps builders more than a day old.
- **Limits:**
  - rustup has no musl build, so `setup/rust` needs glibc.
  - GitVersion on Alpine needs `libstdc++` (ICU is optional: invariant mode is set when it's missing).
  - Terraform's sums are HashiCorp's SHA256SUMS over HTTPS, without its GPG signature.
  - The logins are tested against stubs, not the real providers.

**Flux wait (2026-12-28):** new `deploy/flux-wait`, the Flux counterpart of `deploy/argocd-wait`. Flux has no API server, so it reads the Kustomization, an optional HelmRelease and the workloads they applied with kubectl and the job's kubeconfig; `deploy.yml` gets one from the environment's AWS role (`auth/aws` → `auth/kubernetes`, as for `apply`).
- **Done** when the Kustomization has applied this commit and is Ready on its current generation, the HelmRelease (if given) is Ready on its current generation and on this deploy, and every Deployment, StatefulSet and DaemonSet in their inventories has rolled out, one of them on the digest.
  - "This commit" includes a later one applied after the wait began (Flux can skip ahead, as Argo CD can).
  - A HelmRelease is on this deploy when its chart version carries the commit (`reconcileStrategy: Revision`), or it was deployed after the wait began, or the digest decides.
  - A HelmRelease without an inventory (older Flux) is matched by helm-controller's labels.
- **Fails early** when Flux fails to build or apply this commit (`BuildFailed`, `ReconciliationFailed`, `HealthCheckFailed`, `PruneFailed` on `lastAttemptedRevision`), the Kustomization or HelmRelease stalls, the HelmRelease rolls back or uninstalls, a workload of this deploy passes its progress deadline, or kubectl says forbidden, not found, unauthorized or no Flux CRDs. A failure of an older commit waits. Connection errors are retried.
- **`reconcile: true`** sets `reconcile.fluxcd.io/requestedAt` on the source, the Kustomization and the HelmRelease, which needs patch; without it, get is enough.
- **Wired** into `deploy.yml` (`flux-kustomization`, `flux-helm-release`, `flux-reconcile`, `flux-timeout`; refused with `mode: pr`, with `apply` and with `argocd-application`), `cd.yml` (dev and staging) and `release.yml` (production, push mode).
- **Tests:**
  - `test/flux-wait.sh` (26 checks, bash 3.2) runs it against a fake kubectl replaying Flux and workload JSON.
  - Self-test job `flux-wait`: k3s, a git server (git:// for pushes, smart HTTP for Flux, which takes no git://), pinned Flux v2.10.2 and a get-and-patch service account (`test/fixtures/flux/setup.sh`). It covers a good deploy, a missing image (progress deadline), skip-ahead without reconcile, an identity with no access and a commit Flux can't build.
- **Not covered:** OCIRepository and Bucket sources outside the stubs, and non-EKS clusters through `deploy.yml` (the action itself takes any kubeconfig).

**Flux wait, follow-up (2026-12-28):** three gaps from the review after v1.7.0.
- **Nested Kustomizations and HelmReleases are followed.** The wait reads the inventories down to five levels: Kustomizations it applies must be Ready, and on the same commit when they read the same source; HelmReleases it applies must be Ready on this deploy. Before, a top-level Kustomization (whose inventory holds only Kustomizations) timed out with a digest and passed too early without one.
- **HelmRelease failures count only for this deploy:** an attempt helm-controller made after the wait began (its last attempted revision, generation, config digest or values checksum changed), or the chart built from this commit. A rollback an earlier deploy left no longer fails the next one at its first poll. The newest release is the highest `version` in `status.history`, which Flux doesn't document as ordered.
- **JSON goes to jq through files:** Linux caps one command-line argument at 128 KiB, which the workloads of a large Kustomization pass.
- **Tests:**
  - `test/flux-wait.sh`: 34 checks, with the fake kubectl serving objects by name.
  - The self-test job adds a real HelmRelease, two levels down: the Kustomization `apps` applies `demo-helm`, which applies a HelmRelease of a chart in the manifests repository (`reconcileStrategy: Revision`). It covers a wait on `apps` without `helm-release`, a wait on the HelmRelease without a digest (the chart version must carry the commit), and a missing image that must fail.
  - `test/deploy-checks.sh` (22 checks) runs `deploy.yml`'s check step from the workflow against each combination of the Argo CD, Flux and apply inputs, and checks how the waits are wired in `deploy.yml`, `cd.yml` and `release.yml`.

**The not-built items (2026-12-28 and 2026-12-29):** the gaps left from the original layout, each with must-fail tests.
- **`auth/ssh`:** loads the keys into an `ssh-agent` of its own (a key with a passphrase is refused) and pins host keys (`known-hosts`, or GitHub's from its API; hashed names are refused).
  - A key whose comment names a repository is a deploy key for that repository only. It gets a host alias and `insteadOf` rules for the scp, `ssh://` and `https://` URL forms, and the host key must be pinned.
  - Other keys serve the pinned hosts, with `IdentitiesOnly`.
  - `auth/cleanup` stops the agent and removes the config include.
  - Tests: `test/ssh.sh` (29 checks, bash 3.2). Self-test job `auth-ssh`: an sshd in a container, clones in four URL forms, a general key that can't read a deploy key's repository, a wrong host key, GitHub's real host keys, and cleanup.
- **Vault/OpenBao `cert` method:** TLS client certificate login over https, with an optional role name; an encrypted key is refused. The key files are 0600, and `auth/cleanup` revokes the token with the same certificate (a listener that requires one refuses the revoke without it).
  - Tests: `test/auth.sh` gets a TLS section. The self-test's `auth` job runs a second server with two TLS listeners, one requiring client certificates, for both Vault and OpenBao.
- **`auth/oci`:** GitHub OIDC exchanged at an OCI IAM identity domain (RFC 8693, `requested_token_type=urn:oci:token-type:oci-upst`) for a session token bound to a fresh RSA key, or an API key whose fingerprint is computed and checked.
  - It writes a config outside the workspace, sets `OCI_CLI_*` for the CLI and SDKs and `OCI_*` for the Terraform provider, and links `~/.oci/config` when there is none.
  - No secret or token goes on a command line.
  - Tests: `test/oci.sh` (37 checks) against a stub identity domain over TLS. Self-test job `auth-oci`: the stub receives the job's real GitHub token. Locally, Oracle's Python SDK loaded both configs and signed with them.
  - Not verified against a real identity domain.
- **`deploy/container`:** an image pinned by digest, deployed to ECS (a new task definition revision, other settings and tags kept; CodeDeploy services refused), Cloud Run, or Azure Container Apps. It waits until the new version runs with all the traffic.
  - It fails early on a circuit breaker rollback, a revision that won't get ready, activation failures, pinned traffic, and another deploy racing in.
  - Tests: `test/container.sh` (54 checks) against fake CLIs replaying each platform's JSON (`test/fixtures/container`), and the self-test job `deploy-container` through `action.yml`. Mutants caught: ignoring FAILED, failing at the first poll, Ready on the old revision, skipping the traffic check, accepting Unhealthy, keeping the old ARN.
  - Not run against the real clouds.
- **`integration-test/aws-reaper`:** aws-nuke v3.69.1, pinned in `lib/tools.txt` with checksums from its release, sweeps a sandbox account.
  - A dry run unless `dry-run: false`.
  - It refuses an account other than `account-id`, an account in the blocklist (which can't be empty), a session that is not an assumed role, and resource types aws-nuke doesn't know. aws-nuke adds its own alias checks.
  - It keeps the role it runs as and its policies, the GitHub OIDC provider, resources tagged `ci-steps-keep=true` (including a kept role's policies), and the `keep` lines.
  - The config is written as JSON, so no input can change its structure. The wait for slow deletions is bounded.
  - Tests: `test/reaper.sh` (36 checks; 39 when the real aws-nuke also reads each config) against a fake aws-nuke printing libnuke's lines. Self-test job `aws-reaper`: through `action.yml`, with the real aws-nuke reading the config. Eight mutants of the safety checks caught.
  - Not run against a real account. GCP and Azure have no reaper.
- **Found on the way:**
  - macOS's `/usr/bin/curl` 8.14.1 exits 0 with `-f --retry N` on a refused connection or a 404 (`--retry-all-errors`, or no retry, exits as it should). The new code checks the response, not only curl's exit status.
  - `deploy/terraform`'s `gh_api` trusted the exit status, so `comment.sh` could report a failed post as posted on a macOS runner, and `metrics/dora` could report a failed call as no deployments. Fixed in v1.8.1: both go through `curl_ok` (`lib/common.sh`), which needs a 2xx status. `gh_list` also swallowed a failed page on every platform (`set -e` is off under `|| die`), so a second plan comment could be posted; it now fails. Tests: `test/curl-ok.sh`, `test/terraform-stacks.sh`.
  - GitHub's immutable OIDC subjects (`repo:owner@id/name@id:…`) are the default for repositories created, renamed or transferred after 2026-07-15. The trust examples in the README and `terraform-stacks.yml` showed only the old format. Fixed in v1.8.1.

**Safer releases and deploys (2026-12-30):** the most urgent results of a second gap check, each with tests that fail on the old code.
- **`version/build-number` died on almost any history:** `awk` left at the first match, `git log` got SIGPIPE, and `pipefail` ended the script with no message, so `mobile-release.yml` couldn't release. `awk` now reads to the end. The script had no test. `test/build-number.sh` runs it on histories of 3 to 1,000 commits.
- **A mobile release under a version CD didn't build** stopped at the App Store after Google Play had already shipped. `mobile.yml` now records its X.Y.Z as an artifact name (`mobile-version-1.4.0`), and `mobile-release.yml` compares it in the job every store waits for. Computing the version again wouldn't do: a tag added after CD ran changes GitVersion's answer. Builds made before this have no record and give a warning.
- **`release/npm` always passed `--access public`,** which also makes an existing private package public. Now `access` is empty by default and npm keeps the visibility. The first publish of a scoped package from a repository that isn't public must say. Provenance is added only for public packages of public repositories. The script moved to `publish.sh`; tests: `test/npm-publish.sh`.
- **`deploy/terraform`'s approval check** trusted `author_association`, which organization members have without write access, and excluded only the pull request's author. It now asks GitHub what the approver may do in the repository, and ignores approvals by anyone who wrote a commit (git's author and committer) or pushed one (the repository activity API, which records the account that pushed). No record of the last push: nothing is applied.
- **An older `cd.yml` run could undo a newer deploy.** `deploy/manifests` has `refuse-older`, compared as SemVer before every push attempt; `cd.yml` sets it, and `deploy.yml` checks again right before it applies. A newer deploy that lands in the second between that check and `kubectl apply` can still lose. A `concurrency` group was rejected: GitHub cancels all but the newest waiting run, and a commit without a CD run has no image to release. Its new `queue: max` keeps them all, but the pinned actionlint rejects the key.
- **Not run for real:** a store release, an npm publish, and a Terraform apply. The self-test checks on GitHub that `GITHUB_TOKEN` may read what the version and approval checks ask for.

**Live test repositories (2026-12-30):** ten private repositories (`ci-steps-test-*`) made from `examples/` and `test/fixtures/`, plus the image sandbox. They called the release candidate before v1.9.0 moved `v1`, through a temporary branch whose internal references pointed at itself.
- **Found:** every repository made from the examples failed its first pull request, because `lint/workflows` (zizmor) rejects ci-steps' own `@v1` when the repository has no `.github/zizmor.yml`. Fixed in v1.9.1: `lint/workflows` brings a default policy, and the self-test lints the examples.
- **First real runs:** `build/ios` and `unit-test/ios`, `integration-test/android`, npm, RubyGems and NuGet publishing (GitHub Packages), `mobile.yml` with signing, `mobile-release.yml`, and the approval check against GitHub's API.

**Checks that passed without checking (2026-12-30):** eight fixes from the gap check. Each has a test that fails on the old code.
- **The secret scan saw one commit** in eight pipelines (node, go, rust, ruby, dotnet, docker, mobile, terraform): `actions/checkout` was shallow. They now check out with `fetch-depth: 0`, `test/conventions.sh` requires it of every job that runs `vuln-scan/common`, and the error message gives the `.gitleaksignore` line that accepts an old, revoked secret. **Teams with an old secret in their history will see it fail once.**
- **Terraform stacks:** when the driver failed to list the stacks to validate, none were validated and the run passed (a process substitution hides the exit status).
- **CodeQL was switched off by any API error**, not only by a repository without code scanning. `lib/forge.sh` asks up to four times. After that a public repository, which always has code scanning, runs CodeQL anyway; a private one skips it with a warning, because the licence covers private code only with Code Security.
- **`release/github` took another commit's release for its own.** It compares the tag's commit now. A monorepo's project only gets a warning.
- **`setup/rust` went on after a failed `rustup toolchain install`** (`a && b` as a statement doesn't stop the script when `a` fails), with whatever toolchain the runner had.
- **`vuln-scan/dotnet` failed on any severity:** its jq threshold was an error. The script moved to `audit.sh`.
- **`integration-test/aws-reaper` failed after a large sweep** (`| head -300` and SIGPIPE).
- **README:** `ci.yml` and `cd.yml` take no `tag-prefix`.

**Pinned pipelines (2026-12-30):** a caller that pinned a standard pipeline to a commit still ran whatever `v1` pointed at inside it, because the pipelines called their own actions as `zoro16/ci-steps/<path>@v1`. They use GitHub's `$/<path>` now (generally available since July 2026): this repository at the running commit.
- **Proven on GitHub:** five test repositories called the pipelines by commit, and the job logs show every inner action and nested workflow at that commit. An image signed by a nested `docker.yml` still verifies when it is promoted.
- **The self-test runs the standard pipelines on GitHub now,** from the commit under test. Before, they ran only under act. The first run found a bug: `mobile.yml` with `platforms: android` failed on pull requests over the default store `app-store`, though only a release uploads anything.
- **Needs** runner 2.336.0, and github.com or ghe.com. GitHub Enterprise Server has no `$/`.
- **Tools that don't know `$/` yet:** actionlint 1.7.12 (`lint/workflows` leaves out its two messages about it, also for callers) and act 0.2.99 (`test/act.sh` gives it a rewritten snapshot).
- `test/conventions.sh` refuses `zoro16/ci-steps/...@v1` in a pipeline.

**Smaller findings (2026-12-30):** 29 results of the last review, each reproduced first. The scripts have tests that fail on the old code (`test/guards.sh` is new).
- **A job that hit its time limit counted as passed.** GitHub calls it `cancelled`, and `!cancelled() && !failure()` lets the jobs after it run, the release included (seen on GitHub). Every job now needs every job before it and refuses a cancelled one, and `test/conventions.sh` checks both. Jobs stop after two hours (`timeout-minutes`).
- **Passed without checking:** a committed `trivy.yaml` could hide every finding from `vuln-scan/common`; `vuln-scan/node` audited nothing in a workspace without its own lockfile; a driver that printed no settings applied nothing; `deploy/kubernetes` with no manifests; `release/crate` published the old version for some spellings of it; an App Store build Apple had refused counted as uploaded. A test stage in which no test ran now warns.
- **Wrong result:** `deploy/manifests` pull requests of two images shared a branch; a failed Terraform plan could count as reviewed; `version/tag` took commits from inside a merged pull request; GitHub chose the commit of a GoReleaser tag; AppGallery got the Play build's package name; `rescan.yml` in a monorepo took another project's release, and called every failure a vulnerability; `promote.yml` and `rescan.yml` didn't read a sub-directory's `.trivyignore`.
- **Hardening:** secrets no longer appear among a program's arguments; the Terraform driver doesn't get the job's environment files; corepack and npm are installed at exact versions; the packages of `dotnet.yml` and `ruby.yml` are built without a cache; `auth/vault` warns about plain http.
- **`test/act.sh lint` works again:** a stopped ssh-agent stays a zombie in act's container and counted as running, and `test/compat.sh` mounted a directory the Docker host doesn't have.
- **Callers may notice:** `trivy.yaml` is ignored; a release tag must be on a commit `main` itself was at; the pull request branches of `deploy/manifests` have new names; jobs end after two hours.

**Ten gaps of v1.11.0 (2026-12-31):** the most serious results of the next review. Each fix has a test that fails on the old code, and the self-test runs five of them with the real tools.
- **Broken by v1.11.0:** an integration test that leaves a process in the background (`./server &`) held its step until that process ended, because `lib/run.sh` piped the output to `tee`. The unit tests and the emulator tests had this before. `logged` in `lib/common.sh` ends with the command.
- **Released the wrong thing:** `release/crate` without `package` set the version of the workspace's first crate and published this directory's with its old one; `release/nuget` packed the version a project sets itself, and `--skip-duplicate` hid it; `docker.yml` released a tag that isn't on the default branch; `release/app-store` took every 409 for "already in the submission" and submitted whatever else was in it.
- **Checked nothing:** `static-analysis/node` ran `tsc --noEmit` on a `tsconfig.json` that only lists projects; `lint/docker` passed `.hadolint.yaml` in a variable hadolint doesn't read.
- **Didn't work:** `build/android` looked for a flavor's APK where Gradle puts only bundles; the mobile example limited the `stores` environment to `main`, which shuts out the release tag; a project with versions but no release tags couldn't make its first deploy, and nothing said how to start.
- **Callers may notice:** rules in `.hadolint.yaml` and errors in referenced TypeScript projects count now; `tsc --build` writes what those projects emit; a NuGet package of another version fails the release (a warning when others have the right one).

**Remaining findings of v1.11.0 (2027-01-01):** the rest of that review, about 35, and one found on the way. The scripts have tests that fail on the old code (`test/outcomes.sh` is new).
- **Counted as success:** a VM whose compose file doesn't use the image, or whose container keeps crashing without a healthcheck; a new sync of the old commit in Argo CD; Yarn 1's audit, which failed on any severity and couldn't tell an unfinished audit, and Yarn 2+, which skipped direct dependencies of other workspaces' packages; NuGet sources without vulnerability data; a project Infracost could not read, priced 0; an empty LDAP password (an anonymous bind); a chat message about a run in which nothing ran.
- **Secrets:** the code of pods and the web build saw the iOS signing secrets, and a gemspec the RubyGems key; a failed Azure login made the cleanup log out the runner user's own `~/.azure`; on Forgejo a secret with a `%` was not masked.
- **Releases:** npm, RubyGems and crates.io releases that stopped after publishing could not be run again; GoReleaser's tag stayed when it failed; `release/gem` rewrote every constant that ends in `VERSION`; release tags were checked against `main` also where the default branch has another name; private gems and crates were not possible (`gem-host`, `registry-index`).
- **nuget.org's trusted publishing can't work with `dotnet.yml`:** it wants the workflow file to be in the package's own repository (read in NuGetGallery's source). The pipeline says so at its start, and the README has a job that works, with what each registry expects.
- **One check to require:** `ci.yml`, `mobile.yml` and the self-test end with a job `result`. The protection of `main` requires a pull request since 2027-01-01.
- **Also:** `role-duration-seconds` in `terraform-stacks.yml`; drivers may write to `GITHUB_STEP_SUMMARY` (it goes to `/dev/null`); the App token asks for pull requests only when it opens one; SARIF of two projects no longer replaces each other; `auth/gcp-ssh` works in container jobs; test counts of `go test -json`, Swift Testing and several Jest summaries; an example for the VMs; `queue: max` in the mobile example, so that no build of `main` is dropped; the licence (all rights reserved).
- **Callers may notice:** a deploy to a VM without a healthcheck takes ten seconds longer, and an agent that is already installed has to be installed again for these checks; a release tag must be on the repository's default branch, whatever its name (it was `main`); `notify/webhook` needs `status` or `jobs`; projects in a sub-directory, and the rescan, get new code scanning categories (delete the old ones under *Security → Code scanning → Tool status*); Cordova must be a dependency of the project.
- **Left as it is:** the release lookup of `rescan.yml`, which stops with "set tag" in a repository without GitHub releases.

**Private dependencies and files for the build (2027-01-01):**
- **`auth/dependencies`** (SSH keys through `auth/ssh`, variables, files) runs before every `setup/<language>` in the pipelines. They take secrets `ssh-key` and `dependencies-env`; `ci.yml` and `cd.yml` pass them on. In an image build each variable is a BuildKit secret and the key is the build's SSH agent (new input `ssh` of `build/docker` and `release/docker`), in the stages too: the image that is tested needs its dependencies as well.
- **So stage jobs can get a secret now**, which they never did. It is the caller's choice, and the README says who can read it: everyone who can push a branch. Hence read-only tokens, deploy keys without write access, and `build-secrets` stay with the release job.
- **`mobile.yml`:** secret `build-files` (`.env`, `google-services.json`, `agconnect-services.json`, `GoogleService-Info.plist`), and the symbols of a build as artifacts (`android-symbols`, `ios-symbols`).
- **`cd.yml`:** `build-args`, `build-secrets`, and the Google login they need. `docker.yml` had them; the pipeline that calls it didn't pass them.
- **Not built:** keys of other git servers than GitHub through the pipelines (the action takes `known-hosts`); React Native's source map of an iOS build.

**Findings of v1.12.0 (2027-01-01):** four reviews of the release (its changes, private dependencies and mobile, what a new team meets when it follows the README, silent passes), 56 findings, and a look at how the pins age. The scripts have tests that fail on the old code.
- **Broken by v1.12.0:** a container that `docker compose run` left behind failed every deploy to that VM; `argocd-wait` with a digest only timed out when the image changed without a commit, or when the sync was quicker than its first look; a module the base branch couldn't price failed every pull request, also the one that fixes it; a release tag on `main` was refused where the default branch is `develop` (new input `release-branch`).
- **Counted as success:** with a revision and no digest, `flux-wait` and `argocd-wait` took any newer sync for this deploy, also of an older commit; an image name that matches nothing in the manifests was committed (now a warning, and with `apply: true` the digest must be in what was applied); aws-reaper didn't say which types it could not list; a package built in `prepublishOnly` was published without its build; an unreadable `package.json` counted as "no such script"; empty `stores`, `dockerfiles`, and a `flux-helm-release` without its Kustomization were ignored; documentation tests of Rust crates never ran.
- **First use:** the App Store refuses a second open version, so a new app's 1.0 or a rejected version is renamed; the roles for VMs (`actAs`, `getGuestAttributes`) and for the nightly rescan, npm's conditions for trusted publishing, TestFlight's compliance answer, Play's draft apps, and pnpm's and Yarn 2's own ways to read a token are in the README. Flutter is gone from `mobile.yml`, which never installed it.
- **Private dependencies:** a machine user's key can serve all repositories of an owner over https (comment `git@github.com:acme`); `terraform-cost.yml` takes both secrets; paths of `build-files` may have spaces; values that are no secret aren't masked, because the runner drops job outputs that contain a masked value; a file in a generated `android/` no longer keeps `expo prebuild` from running without a word.
- **Secrets:** values of `tf-vars` are hidden in the plan comment; Docker's build record, an artifact with an unmasked log, is off; `terraform-stacks.yml` cleans up after itself on self-hosted runners; npm builds that ship restore no cache.
- **Two calls in one run** (a monorepo) no longer upload artifacts of the same name.
- **Pins age:** Dependabot watches actions only. `test/outdated.sh` and `outdated.yml` (weekly) compare `lib/tools.txt` and the scanner images with the vendors' releases; cosign, GoReleaser, hadolint and setup-ruby (Ruby 4.1) were behind. The self-test runs weekly too.
- **Callers may notice:** artifacts of a project in a sub-directory have its name at the end (`sarif-node-services-api`, `npm-package-services-api`), and the rescan's has the image and tag (`sarif-rescan-<image>-<tag>`); `cargo test --doc` runs in the unit tests; a package with only `prepublishOnly` fails the release; `argocd-wait` and `flux-wait` with a revision and no digest wait for that very commit; an agent installed on a VM has to be installed again.
- **Left as it is:** one mobile app per repository; CodeQL for Rust and C# runs without the private dependencies; with trusted publishing, a second run after a private npm package was published fails, because npm can't look it up without a token.

**Regressions of v1.13.0 (v1.13.1, 2027-01-02):** found by the review of that release, and confirmed with the real tools, where v1.12.0 passes and v1.13.0 fails.
- **`unit-test/rust`** ran `cargo test --doc` for every library. Cargo refuses it for a crate that is only a `cdylib` or `staticlib` (Python extensions, Node addons, C libraries). It runs for `lib`, `rlib` and proc-macro crates now, and the self-test has a cdylib.
- **`integration-test/docker`** gave its stack to the test command as `COMPOSE_FILE` and `COMPOSE_PROJECT_NAME`, which also redirected Compose files the command starts itself. The command gets `$COMPOSE` instead (`$COMPOSE exec -T api …`).
- **.NET 9** leaves GitHub's runner images from 2027-01-04, and the pipeline could install one SDK only. New input `dotnet-version` in `dotnet.yml` and `ci.yml`; several versions install side by side.
- **Callers may notice:** a command that relied on v1.13.0's `COMPOSE_FILE` uses `$COMPOSE` now.

**Findings of v1.13.0 (v1.14.0, 2027-01-02):** four reviews of that release (regressions, re-runs, documentation against a first use, trust boundaries), each finding reproduced before it was fixed.
- **Who can release.** The documentation treated limited environments as optional. They aren't: whoever can push a branch can run their own workflow in an environment that allows every branch, and get its secrets and roles. New README section "Who can release", and the examples say so. `cd.yml` can push the image from an environment (`image-environment`).
- **A scan that reports less than it found:**
  - gitleaks reads `git log`, which shows neither files marked `-diff` nor lines typed in a merge. The attributes are ignored now, and today's files are scanned as well; a line counts when git blames a merge commit for it.
  - `.trivyignore` hid misconfigurations and licences without a word. They are listed.
  - A scanner that leaves no report fails the step.
- **The package a release job is given** comes from a job that ran dependencies. Its name must be the repository's own now: npm, gem and NuGet, as crates had.
- **Which run counts as CD's:** the mobile release and the build number took any run on the commit, a pull request's too. Only runs on CD's branch of this repository count.
- **npm** ends direct publishing with tokens on 2027-02-28: new input `staged`, and a warning on npmjs.com. NuGet keys last 30 days; documented.
- **Running something again or stopping it:**
  - CD on a commit that was released since pushed its rebuilt image over the release's version tag.
  - With `apply: true`, `deploy.yml` applied the overlay as it was before the push, so another service's image that was pushed meanwhile went back to the old one.
  - An image was tagged before it was signed.
  - A draft release that a killed run left counted as done.
  - An App Store submission couldn't be run again.
  - A cancelled Terraform apply was killed and left the state locked. Terraform gets one interrupt now, also five minutes before the time limit (`timeout-minutes`).
  - Production in push mode took an older version (`refuse-older`).
  - `cd.yml` and `release.yml` of a mobile app, and two deploys to a VM, could overlap: the examples have a `concurrency` group.
- **First use:** the Vault role command was refused as written; a crate for another registry failed in the `package` job; AKS with Entra ID lacked `kubelogin`; Flux reconcile needs `get` too; Cloud Run needs a reader role; Dex needs a form field (`extra-fields`); `aws-reaper` deleted its own role's policy.
- **Two calls for one directory in a run** had artifacts of the same name: input `artifact-name`.
- **Callers may notice:**
  - a secret that was hidden before fails the scan, and is accepted with the line it prints;
  - production in push mode refuses an older version (`refuse-older: false` for a rollback);
  - a package with `prepublishOnly` is judged by its files, no longer by its scripts;
  - a draft release stops a release with files;
  - the artifacts of `terraform-stacks.yml` are called `sarif-stacks` and `sarif-stacks-workflows`;
  - a re-run of CD on a released commit pushes `sha-*` and `tree-*` only.
- **Left as it is:** zizmor follows `.gitignore` only when asked to, so that is off now; `yarn npm audit` follows `.yarnrc.yml`, and `skip` is the caller's: both are in the README as files for CODEOWNERS.
