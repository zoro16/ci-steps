# ci-steps

Reusable GitHub Actions **composite actions**, one per CI step. You choose which steps run and in what order. See [PLAN.md](PLAN.md) for the full roadmap.

## Available

| Action | What it does |
|---|---|
| `auth/vault` | Log in to **HashiCorp Vault or OpenBao** (jwt/GitHub OIDC, approle, kubernetes, ldap, userpass, token) and export secrets as masked env vars |
| `auth/oidc-token` | Get the job's GitHub OIDC JWT for any audience (custom STS, IdP token exchange) |
| `auth/command` | Escape hatch: any command that prints `{"ENV": "value"}`, e.g. 1Password, Doppler, Infisical, your own script |
| `auth/cleanup` | Revoke tokens and blank exported vars. **Run last with `if: always()`** |
| `version` | GitVersion 7 → `semver`, `major-minor-patch`, `major`, `sha`, … |
| `vuln-scan/common` | Trivy (dependencies + IaC misconfig) and gitleaks (secrets), SARIF to code scanning. Linux runners |
| `release/github` | Tag and GitHub release for a version; re-runs skip an existing release |
| `auth/aws` · `auth/azure` · `auth/gcp` | Cloud login with GitHub OIDC (IAM role · Entra ID federated credential, which also exports `ARM_*` for Terraform · Workload Identity Federation) |
| `auth/registry` | `docker login`: ECR/ACR/Artifact Registry use the cloud session, ghcr.io the job token, others username/password |
| **Node.js** | |
| `setup/node` | Node (from `.nvmrc`/`.node-version` or LTS) and install via npm/pnpm/yarn, detected from the lockfile |
| `lint/node` · `unit-test/node` · `integration-test/node` | Run `lint` / `test` / `test:integration` scripts (or a `command`) |
| `static-analysis/node` | `typecheck` script (or `tsc --noEmit`) + CodeQL |
| `vuln-scan/node` | `npm`/`pnpm`/`yarn audit`, gated at `high` |
| `release/npm` | Set version, publish with trusted publishing (OIDC) or a token, provenance, `next` tag for pre-releases |
| **Docker** | |
| `setup/docker` | Buildx (+ QEMU for other architectures) |
| `build/docker` | Build once and load locally: the image the next four steps test |
| `lint/docker` | hadolint |
| `unit-test/docker` | container-structure-test |
| `integration-test/docker` | Compose up `--wait`, run a test command, always tear down |
| `static-analysis/docker` | dockle |
| `vuln-scan/docker` | Trivy image scan, SARIF |
| `release/docker` | Multi-arch push tagged `1.2.3`/`1.2`/`1`/`latest`/`sha-…`, SBOM + provenance, cosign keyless signing |

Runner requirements: bash, curl and jq for every action, plus docker (with compose) for `vuln-scan/*` and the Docker steps. GitHub-hosted Ubuntu runners have all of these.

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

      - uses: your-org/ci-steps/auth/vault@v1
        with:
          url: https://bao.example.com
          role: ci-my-repo            # jwt role bound to this repo's OIDC claims
          secrets: |
            secret/data/ci/my-repo  sonar_token | SONAR_TOKEN
            database/creds/ci       username    | DB_USER
            database/creds/ci       password    | DB_PASS

      - id: v
        uses: your-org/ci-steps/version@v1
      - uses: your-org/ci-steps/vuln-scan/common@v1
      # … lint / test steps in any order …
      - uses: your-org/ci-steps/release/github@v1
        if: github.ref == 'refs/heads/main'
        with:
          version: ${{ steps.v.outputs.semver }}

      - uses: your-org/ci-steps/auth/cleanup@v1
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
      - uses: your-org/ci-steps/setup/docker@v1
        with: { platforms: linux/arm64 }
      - uses: your-org/ci-steps/lint/docker@v1
      - id: img
        uses: your-org/ci-steps/build/docker@v1
      - uses: your-org/ci-steps/unit-test/docker@v1
        with: { image: '${{ steps.img.outputs.image }}' }
      - uses: your-org/ci-steps/integration-test/docker@v1
        with: { image: '${{ steps.img.outputs.image }}', command: 'curl -fsS localhost:8080/health' }
      - uses: your-org/ci-steps/static-analysis/docker@v1
        with: { image: '${{ steps.img.outputs.image }}' }
      - uses: your-org/ci-steps/vuln-scan/docker@v1
        with: { image: '${{ steps.img.outputs.image }}' }
      - uses: your-org/ci-steps/auth/registry@v1
        with: { registry: ghcr.io }
      - uses: your-org/ci-steps/release/docker@v1   # needs packages write + id-token write (signing)
        with: { image: 'ghcr.io/${{ github.repository }}', version: '${{ steps.v.outputs.semver }}' }
```

## Conventions (frozen at v1)

`test/conventions.sh` enforces the mechanical rules in CI. Breaking any rule below means `v2`.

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
- **Two kinds of stage steps.** Steps that run your project's own commands take `script` (a `package.json` script name) and `command` (an override). Steps that wrap a tool take that tool's config instead (`configs`, `compose-file`, `ignore`, …).
- **Secrets never go into outputs.** They are masked env vars, and `auth/cleanup` blanks them.
- **No `${{ }}` inside `run:`.** Values reach scripts through `env:`, which prevents script injection.
- **Everything is pinned.** Third-party actions use full commit SHAs and container images use digests. Downloaded binaries are checksum-verified on every run.

## Notes

- Secrets go to env vars only. Composite actions can't declare dynamic outputs, and outputs that contain secrets don't cross jobs.
- `auth/vault` reads each path once, so a dynamic engine (database, ldap, aws) gives a matching username/password pair.
- Set `CI_STEPS_CACHE` to a persistent directory (for example on self-hosted runners) to keep the Trivy DB and tool binaries between runs. Unset, they go to `RUNNER_TEMP`.
- Env names like `PATH`, `LD_*`, `GITHUB_*` and `NODE_OPTIONS` are refused.

## Development

```sh
bao server -dev -dev-root-token-id=root &         # or: vault server -dev
VAULT_ADDR=http://127.0.0.1:8200 ROOT_TOKEN=root test/auth.sh
```

Run the whole self-test locally as GitHub Actions with [nektos/act](https://github.com/nektos/act):

```sh
test/act.sh                # every job; or: test/act.sh node docker
```

Everything is downloaded once and reused: action repos (act offline mode), the Trivy DB, tool binaries and the .NET SDK (in `~/.cache/ci-steps`), Node and GitVersion (act's `act-toolcache` volume), and the npm and buildx caches (act's cache server). Logs go to `~/.cache/ci-steps/logs/`. Under act, OIDC, CodeQL and SARIF upload don't exist; the workflow skips those checks there.

CI (`.github/workflows/self-test.yml`) runs actionlint and shellcheck, the auth tests against OpenBao **and** Vault, GitVersion, vuln-scan against generated bad fixtures (the gates must fail), `release/github` against a stub `gh`, the full Node stage set on a fixture package (publish as a dry run), and the full Docker stage set, pushing to a throwaway local registry and checking every tag's digest. `release.yml` (manual) releases this repo with its own actions and moves the `v1` tag.
