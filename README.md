# ci-steps

Reusable GitHub Actions **composite actions**, one per CI step. You choose which steps run and in what order. See [PLAN.md](PLAN.md) for the full roadmap.

## Available (phase 1)

| Action | What it does |
|---|---|
| `auth/vault` | Log in to **HashiCorp Vault or OpenBao** (jwt/GitHub OIDC, approle, kubernetes, ldap, userpass, token) and export secrets as masked env vars |
| `auth/oidc-token` | Get the job's GitHub OIDC JWT for any audience (custom STS, IdP token exchange) |
| `auth/command` | Escape hatch: any command that prints `{"ENV": "value"}`, e.g. 1Password, Doppler, Infisical, your own script |
| `auth/cleanup` | Revoke tokens and blank exported vars. **Run last with `if: always()`** |
| `version` | GitVersion 7 → `semVer`, `majorMinorPatch`, `major`, `sha`, … |
| `vuln-scan/common` | Trivy (dependencies + IaC misconfig) and gitleaks (secrets), SARIF to code scanning. Linux runners |
| `release/github` | Tag and GitHub release for a version; re-runs skip an existing release |

Runner requirements: bash, curl and jq for every action, plus docker for `vuln-scan/common`. GitHub-hosted Ubuntu runners have all four.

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
          version: ${{ steps.v.outputs.semVer }}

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

## Notes

- Secrets go to env vars only. Composite actions can't declare dynamic outputs, and outputs that contain secrets don't cross jobs.
- `auth/vault` reads each path once, so a dynamic engine (database, ldap, aws) gives a matching username/password pair.
- Env names like `PATH`, `LD_*`, `GITHUB_*` and `NODE_OPTIONS` are refused.

## Development

```sh
bao server -dev -dev-root-token-id=root &         # or: vault server -dev
VAULT_ADDR=http://127.0.0.1:8200 ROOT_TOKEN=root test/auth.sh
```

CI (`.github/workflows/self-test.yml`) runs actionlint, shellcheck, the auth tests against OpenBao **and** Vault, GitVersion, and vuln-scan against generated bad fixtures (the gates must fail). `release.yml` (manual) releases this repo with its own actions and moves the `v1` tag.
