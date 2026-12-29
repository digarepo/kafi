# Pull-Based Deployment (staging + production)

Deployment mechanism that removes the dependency on inbound SSH connectivity
from GitHub Actions to cPanel. Instead of GitHub pushing files over SSH/SCP,
the cPanel server **pulls** verified build artifacts from GitHub over outbound
HTTPS using the GitHub REST API.

```
GitHub Actions (build)  ──artifact──▶  GitHub artifact storage
                                              ▲
                                              │ HTTPS GET (outbound only)
cPanel (pull-deploy.sh)  ─────────────────────┘
```

Deployment is always initiated manually on the server. Nothing deploys
automatically — not pushes, not schedules.

## Components

| Piece | Location | Purpose |
|---|---|---|
| Reusable artifact workflow | `.github/workflows/prepare-artifacts-reusable.yml` | All build/package/manifest/publish logic, parametrized by environment |
| Staging caller | `.github/workflows/prepare-staging-artifacts.yml` | Builds `kafi-staging-deploy` from **dev** only |
| Production caller | `.github/workflows/prepare-production-artifacts.yml` | Builds `kafi-production-deploy` from **main** only |
| Deploy script | `deployment/pull-deploy.sh` | Server-side puller: download, verify, backup, deploy, health-check, rollback |
| JSON helper | `deployment/pull-json.js` | Robust JSON parsing using the cPanel account's Node.js (no jq needed) |
| Test suite | `deployment/tests/run-tests.sh` | 29 end-to-end tests with a fake curl and fixture artifacts |

## Environment isolation

The two environments are isolated at every layer. A staging artifact can
never reach production, and the reverse, even if an operator mistypes:

| Layer | staging | production |
|---|---|---|
| Source branch (enforced in workflow AND server-side) | `dev` | `main` |
| Artifact name | `kafi-staging-deploy` | `kafi-production-deploy` |
| Manifest `environment` | `staging` | `production` |
| App directories | `~/staging.kafitour.com`, `~/staging-admin.kafitour.com`, `~/staging-api.kafitour.com` | `~/kafitour.com`, `~/admin.kafitour.com`, `~/api.kafitour.com` |
| State files | `~/deploy-state/last-sha-staging`, `last-pull-deploy-staging` | `~/deploy-state/last-sha-production`, `last-pull-deploy-production` |
| Backups | `~/deploy-backups/staging/<ts>/` | `~/deploy-backups/production/<ts>/` |
| Logs | `~/deploy-logs/pull-deploy-staging-<ts>.log` | `~/deploy-logs/pull-deploy-production-<ts>.log` |
| Lock | `pull-deploy-staging.lock` | `pull-deploy-production.lock` |
| Health checks | staging URLs | production URLs |

Selection rules:

- Omitting `--env` always means **staging** (backward compatible with the
  originally deployed commands).
- Production requires explicit `--env production` on every invocation,
  including rollback.
- A specific `--run-id N` or `--sha SHA` is always required for deployment —
  there is no "deploy latest" shortcut.

## One-time server setup

### 1. Create the GitHub token (fine-grained, read-only)

1. GitHub → **Settings** → **Developer settings** → **Personal access tokens** → **Fine-grained tokens** → **Generate new token**
2. **Repository access**: select only `digarepo/kafi`
3. **Permissions**: repository permission **`Actions: Read-only`** — nothing else
4. Set an expiration you are comfortable rotating (e.g. 1 year)
5. Copy the token once — it is shown only once

This token can only read workflow artifacts and run metadata. It cannot read
or write code, secrets, or any other repository data. The same token serves
both environments — it never grants deployment ability by itself; deployment
always requires shell access to the cPanel account.

### 2. Install the script and token on cPanel

Via cPanel Terminal (or any working SSH session):

```bash
mkdir -p ~/kafi-deploy ~/.config/kafi-deploy
# copy pull-deploy.sh and pull-json.js into ~/kafi-deploy/
# (paste contents via the cPanel File Manager editor, or scp if SSH works)
chmod +x ~/kafi-deploy/pull-deploy.sh

# store the token outside any web-accessible directory, owner-only
printf '%s\n' 'github_pat_YOUR_TOKEN_HERE' > ~/.config/kafi-deploy/token
chmod 600 ~/.config/kafi-deploy/token
```

Verify installation:

```bash
ls -l ~/kafi-deploy/pull-deploy.sh ~/kafi-deploy/pull-json.js
cat ~/.config/kafi-deploy/token | head -c 12   # should show github_pat_
~/kafi-deploy/pull-deploy.sh --help
```

`~/.config` is outside every document root, so the token is never
web-accessible. The script never prints it, and passes it to curl through a
config file so it never appears in process listings either.

**Already running the staging-only version?** Replace both files in
`~/kafi-deploy/` with the new versions — the staging commands you already
use keep working unchanged. Then migrate any existing backups into the new
isolated layout (optional, they are only needed for rollback of pre-change
deployments):

```bash
mkdir -p ~/deploy-backups/staging
# move only top-level timestamped backup dirs, if any exist:
for d in ~/deploy-backups/2*/; do [ -d "$d" ] && mv "$d" ~/deploy-backups/staging/; done
```

## Deploying staging

### Step 1 — build the artifacts on GitHub

Artifacts build automatically on every push to `dev` (temporary, until the
workflow reaches `main`), or manually: GitHub → **Actions** → **Prepare
Staging Artifacts** → **Run workflow** → branch `dev`. The run summary
prints the exact deploy command including its run ID.

### Step 2 — deploy on cPanel

```bash
# by run id (exact build):
~/kafi-deploy/pull-deploy.sh --run-id 123456789

# or by commit sha (picks the newest successful dev build of that commit):
~/kafi-deploy/pull-deploy.sh --sha 1eaf58e

# validate only, change nothing:
~/kafi-deploy/pull-deploy.sh --run-id 123456789 --dry-run
```

### Step 3 — verify

```bash
cat ~/deploy-state/last-pull-deploy-staging
curl -sI https://staging.kafitour.com/ | head -1
curl -sI https://staging-admin.kafitour.com/ | head -1
curl -s https://staging-api.kafitour.com/api/health
```

## Deploying production

Production is the same mechanism with explicit selection and stricter
provenance. There is **no automatic path**: artifacts must be built from
`main`, and deployment is always a deliberate operator action.

### Prerequisites (one-time coordination)

1. **Merge the pull-based implementation to `main`.** Before doing so,
   disable the SSH-based workflow so the merge itself cannot trigger it:
   GitHub → Actions → *Deploy Production* → `⋯` → **Disable workflow**.
   Once disabled, `deploy-production.yml` is inert and can be removed in a
   later cleanup commit.
2. After the merge, `Prepare Production Artifacts` appears in the Actions UI
   (workflows are only dispatchable once present on the default branch) and
   also builds automatically on every push to `main`. The workflow only
   produces artifacts — nothing deploys.
3. Replace `~/kafi-deploy/pull-deploy.sh` and `~/kafi-deploy/pull-json.js`
   with the versions from `main` (same files serve both environments).

### Step 1 — build or pick the artifact

Every push to `main` builds production artifacts automatically. Find the run:
GitHub → Actions → **Prepare Production Artifacts** → pick the successful
run for the commit you want. Note the run ID from the URL or the run summary.

### Step 2 — validate, then deploy

```bash
# validate first — downloads + verifies everything, changes nothing:
~/kafi-deploy/pull-deploy.sh --env production --run-id 123456789 --dry-run

# deploy:
~/kafi-deploy/pull-deploy.sh --env production --run-id 123456789

# or by commit sha:
~/kafi-deploy/pull-deploy.sh --env production --sha 1eaf58e
```

The script verifies, before touching anything live:

- the workflow run succeeded **and built the `main` branch**,
- the artifact is named `kafi-production-deploy`,
- the manifest says `environment: "production"` and `ref: "main"`,
- all SHA-256 checksums, tarball path safety and required files.

### Step 3 — verify production

```bash
cat ~/deploy-state/last-pull-deploy-production
curl -sI https://kafitour.com/ | head -1
curl -sI https://admin.kafitour.com/ | head -1
curl -s https://api.kafitour.com/api/health
```

## Rollback

Every deployment backs up the current applications first, into the
environment's own backup tree (last 2 generations retained). If a deployment
fails its health checks, rollback happens **automatically**.

Manual rollback at any time — note that rollback is per environment:

```bash
# staging:
~/kafi-deploy/pull-deploy.sh --rollback
~/kafi-deploy/pull-deploy.sh --rollback 20261226-101500

# production:
~/kafi-deploy/pull-deploy.sh --env production --rollback
~/kafi-deploy/pull-deploy.sh --env production --rollback 20261226-101500

# list available backups:
ls ~/deploy-backups/staging/ ~/deploy-backups/production/
```

Rollback fidelity: the restore first removes files that were **introduced
after the backup was taken** (everything in the app dir except the Passenger
`tmp/`), then extracts the backup. The result is the exact pre-deployment
state — not a merge of old and new. Because backups capture the full app
directory including `.env` and `node_modules` seconds before deployment, no
runtime configuration is lost. Rollback requires no token and no network.

## Database migrations — read before production deployment

Migrations are **never** run by this mechanism, matching the existing
deployment architecture: 40 migration files exist under
`database/migrations/`, nothing in the API startup or in any deployment path
applies them automatically, and this pull mechanism does not change that.

Operational implication: if a release contains schema changes, the ordering
of *migrate vs. deploy* is a deliberate human decision:

- **Backward-compatible schema first** (additive changes: new tables, new
  nullable columns) is the safe order — apply the migration manually first,
  then deploy the code that uses it.
- If code is deployed that expects a schema the production database does not
  have, the API typically fails at runtime. The post-deployment health check
  (`/api/health`) only proves the process boots — depending on when the
  failing query runs, a schema mismatch may surface only later. **Check the
  diff for migration changes before every production deploy** (`git log` the
  `database/migrations/` directory between the deployed and target SHA).
- Do not add automatic migration execution to the artifact workflow or the
  deploy script without explicit approval — a failed mid-deploy migration is
  far harder to recover than a failed deploy (code rolls back cleanly;
  half-applied schema changes do not).

## Concurrency and the legacy SSH workflows

- The SSH-based staging workflow is already disabled. Keep it disabled.
- Before merging to `main`, disable the SSH-based **Deploy Production**
  workflow (see above) — otherwise the merge push triggers it.
- The pull script protects itself per environment with `flock` (atomic
  `mkdir` fallback): overlapping runs of the same environment fail fast;
  staging and production never block each other.
- Both mechanisms write `~/deploy-state/last-sha-<env>` in the same format,
  so the SSH flow's incremental detection remains correct if ever
  re-enabled.

## Security properties

- Environment isolation is defense-in-depth: branch provenance is enforced
  in the artifact workflow itself, then re-verified server-side from the
  run's `head_branch` AND the manifest `ref`; artifact names differ per
  environment; the manifest `environment` must match exactly; app
  directories, state, backups, logs and locks are all separate.
- Every package tarball is verified against the SHA-256 checksums in the
  manifest before extraction.
- Tarball entries are rejected if they contain absolute paths or `..`
  traversal segments; artifact zips must be flat archives.
- TLS certificate verification is never disabled; redirects are restricted
  to HTTPS.
- The token is read-only (`actions:read`), stored owner-only outside
  document roots, passed to curl via config file (never in the process
  list), and never logged.
- The artifact workflow scans packages for accidentally-included secret
  files (`.env*`, private keys) and fails the build if any are found.
- No new inbound ports or public endpoints; the server only makes outbound
  HTTPS requests to `api.github.com`.

## Requirements on the server (verified present on this cPanel account)

`bash, curl, tar, gzip, unzip, sha256sum, flock, find, node (v24+)` — plus
standard coreutils. `flock` is preferred for locking; the script falls back
to atomic `mkdir` locking if it is ever missing.

## Limitations and assumptions

- **Artifact availability**: GitHub artifacts are kept for 30 days.
  Deploy within that window.
- **Artifact size**: packages are complete (production `node_modules`
  bundled). Expect a few hundred MB per artifact download.
- **Disk usage**: each environment keeps up to 2 backup generations under
  `~/deploy-backups/<env>/` — each generation is a full copy of the three
  app directories including `node_modules`. With two environments this is
  up to 4 full copies; monitor the account disk quota and reduce
  `BACKUP_GENERATIONS` to 1 if space becomes tight.
- **Additive deployment, exact rollback**: deployment extraction overwrites
  but does not delete files removed from the repo (same as the SSH flow);
  `.env` files, storage and server configuration are preserved. Rollback,
  by contrast, restores the exact prior state and removes anything the
  failed deployment introduced.
- **`--sha` resolution** scans the 30 most recent successful runs of the
  environment's artifact workflow; use `--run-id` for older builds.
- **Rate limits**: at most 4 API requests per deployment — negligible.
- **Production artifact workflow availability**: `workflow_dispatch` for
  production only appears after the workflow file reaches `main`; the
  automatic push trigger on `main` covers artifact creation regardless.

## Testing

The test suite runs anywhere with bash + node (no network, no GitHub):

```bash
bash deployment/tests/run-tests.sh
```

29 tests cover: happy path, sha resolution, environment rejection, checksum
corruption, path traversal, missing files, locking, dry-run, health-check
rollback, manual rollback, missing token, backup rotation — plus
environment-isolation tests (cross-env artifact rejection at the branch,
artifact-name and manifest layers, production happy path, backward
compatibility without `--env`, both environments coexisting in one home,
production rollback, invalid `--env` rejection), rollback-fidelity tests
(files introduced by a failed deployment are removed, corrupted files
restored, `.env` preserved), and regression tests for restricted
shared-hosting environments (no process substitution or `/dev/fd` use, no
early-exiting consumers piped from tar listings, fixture tarballs
reproducing the real artifact's adversarial entry positions, exact-match
validation strictness).

The staging path was additionally verified end-to-end against a real
GitHub-generated artifact (run `52513134456`, artifact `18140413221`):
download, extraction, checksums, validation, deployment, backup,
health-checks and cross-environment rejection.

## Portability notes for restricted cPanel environments

- The script deliberately avoids Bash **process substitution** (`<(...)`)
  and any `/dev/fd` dependency: restricted shared hosts (CageFS/CloudLinux)
  often lack `/dev/fd`. Manifest parsing writes Node output to a regular
  file inside the private work dir and reads it back.
- The artifact zip is validated *before* extraction (flat whitelist of
  filenames, no nesting, no traversal) and the extracted layout is verified
  *immediately after* extraction.
- `HOME` is canonicalized to an absolute path at startup; the script fails
  fast if no usable home directory can be determined.
- Required-file validation never pipes `tar` output into `grep -q`: under
  `pipefail` that is a race (grep exits at the first match, tar dies of
  SIGPIPE, the pipeline falsely reports failure). Each tarball is listed
  exactly once into a regular file and matched with `grep -Fx` — exact
  fixed-string line matching, no regex ambiguity, no SIGPIPE, and roughly
  4x faster than re-decompressing each tarball per required file.
