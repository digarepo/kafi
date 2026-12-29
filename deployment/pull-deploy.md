# Pull-Based Staging Deployment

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

## Components

| Piece | Location | Purpose |
|---|---|---|
| Artifact workflow | `.github/workflows/prepare-staging-artifacts.yml` | Builds complete staging packages on GitHub runners, publishes them as the `kafi-staging-deploy` artifact with a signed-content manifest |
| Deploy script | `deployment/pull-deploy.sh` | Server-side puller: download, verify, backup, deploy, health-check, rollback |
| JSON helper | `deployment/pull-json.js` | Robust JSON parsing using the cPanel account's Node.js (no jq needed) |
| Test suite | `deployment/tests/run-tests.sh` | 20 end-to-end tests with a fake curl and fixture artifacts |

## One-time server setup

### 1. Create the GitHub token (fine-grained, read-only)

1. GitHub → **Settings** → **Developer settings** → **Personal access tokens** → **Fine-grained tokens** → **Generate new token**
2. **Repository access**: select only `digarepo/kafi`
3. **Permissions**: repository permission **`Actions: Read-only`** — nothing else
4. Set an expiration you are comfortable rotating (e.g. 1 year)
5. Copy the token once — it is shown only once

This token can only read workflow artifacts and run metadata. It cannot read
or write code, secrets, or any other repository data.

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

`~/.config` is outside `~/staging.kafitour.com` and every other document
root, so the token is never web-accessible. The script never prints it, and
passes it to curl through a config file so it never appears in process
listings either.

## Deploying a staging build

### Step 1 — build the artifacts on GitHub

GitHub → **Actions** → **Prepare Staging Artifacts** → **Run workflow** →
branch `dev` → **Run workflow**. Wait for the run to succeed. The run summary
prints the exact deploy command including its run ID.

### Step 2 — deploy on cPanel

```bash
# by run id (exact build):
~/kafi-deploy/pull-deploy.sh --run-id 123456789

# or by commit sha (picks the newest successful build of that commit):
~/kafi-deploy/pull-deploy.sh --sha 1eaf58e
```

### Step 3 — verify

```bash
# script output ends with "Deployment complete"
# check state:
cat ~/deploy-state/last-pull-deploy-staging
cat ~/deploy-state/last-sha-staging

# check the sites:
curl -sI https://staging.kafitour.com/ | head -1
curl -sI https://staging-admin.kafitour.com/ | head -1
curl -s https://staging-api.kafitour.com/api/health
```

### Dry run (validate without changing anything)

```bash
~/kafi-deploy/pull-deploy.sh --run-id 123456789 --dry-run
```

Downloads and fully validates the artifact — environment, provenance,
checksums, path safety, required files — without touching the app
directories.

## Logs

Every run writes `~/deploy-logs/pull-deploy-<timestamp>.log` and mirrors it
to stdout. The token is never written to logs.

## Rollback

Every deployment backs up the current applications first (kept in
`~/deploy-backups/<timestamp>/`, last 2 generations retained).

If a deployment fails its health checks, the script rolls back
**automatically** — you will see `rolled back` in the output.

Manual rollback at any time:

```bash
# most recent backup:
~/kafi-deploy/pull-deploy.sh --rollback

# a specific backup:
ls ~/deploy-backups/
~/kafi-deploy/pull-deploy.sh --rollback 20261226-101500
```

Rollback restores files additively (like the deploy itself) and signals
Passenger restarts. It does not require a token or network access.

## Concurrency: pull vs. the old SSH workflow

The SSH-based `Deploy Staging` workflow (push-triggered on `dev`) and this
pull mechanism must **never deploy at the same time**. During the pull-based
testing phase:

1. **Disable the push-triggered staging workflow**: GitHub → Actions →
   *Deploy Staging* → `⋯` → **Disable workflow**. Re-enable it only if the
   pull mechanism is abandoned.
2. The pull script protects itself with a lock (`flock` on
   `~/deploy-state/pull-deploy.lock`); overlapping pull runs fail fast with a
   clear message.
3. Both mechanisms write `~/deploy-state/last-sha-staging` in the same
   format, so if the SSH flow is ever re-enabled, its incremental
   affected-app detection continues from the correct base.
4. Production (`Deploy Production` on `main`) is **untouched** and continues
   to use the SSH workflow. Do not run pull deployments against production
   directories — the script is environment-locked to staging by both the
   manifest check and the directory configuration.

## Security properties

- Staging artifacts carry `environment: "staging"` in the manifest; the
  script refuses anything else — a staging artifact cannot be deployed to
  production directories even by accident.
- Every package tarball is verified against the SHA-256 checksums in the
  manifest before extraction.
- Tarball entries are rejected if they contain absolute paths or `..`
  traversal segments.
- TLS certificate verification is never disabled; redirects are restricted
  to HTTPS.
- The token is read-only (`actions:read`), stored owner-only outside
  document roots, passed to curl via config file (never in the process list),
  and never logged.
- The artifact workflow scans packages for accidentally-included secret
  files (`.env*`, private keys) and fails the build if any are found.
- No new inbound ports or public endpoints are introduced; the server only
  makes outbound HTTPS requests to `api.github.com`.

## Requirements on the server (verified present on this cPanel account)

`bash, curl, tar, gzip, unzip, sha256sum, flock, node (v24+)` — plus standard
coreutils. `flock` is preferred for locking; the script falls back to atomic
`mkdir` locking if it is ever missing.

## Limitations and assumptions

- **Artifact availability**: GitHub artifacts are kept for 30 days
  (configurable in the workflow). Deploy within that window.
- **Artifact size**: packages are complete (production `node_modules`
  bundled). Expect a few hundred MB per artifact download; deploys transfer
  over the server's outbound connection, which is typically fast.
- **Disk usage**: each deployment keeps up to 2 backup generations under
  `~/deploy-backups/` — each generation is a full copy of the three app
  directories including `node_modules`. Monitor the account disk quota; if
  space becomes tight, reduce `BACKUP_GENERATIONS` in the script to 1.
- **Additive extraction**: like the existing SSH flow, extraction overwrites
  but does not delete files removed from the repo. `.env` files, storage and
  server configuration are preserved for the same reason.
- **Database migrations**: never run by this mechanism (same as the existing
  deployment architecture). Migrations remain a manual, deliberate operation.
- **`--sha` resolution** scans the 30 most recent successful runs of the
  artifact workflow; use `--run-id` for older builds.
- **Rate limits**: the script makes at most 4 API requests per deployment —
  negligible against GitHub's authenticated rate limits.

## Testing

The test suite runs anywhere with bash + node (no network, no GitHub):

```bash
bash deployment/tests/run-tests.sh
```

20 tests cover the happy path, sha resolution, environment rejection,
checksum corruption, path traversal, missing files, locking, dry-run,
health-check rollback, manual rollback, missing token, backup rotation,
plus regression tests for restricted shared-hosting environments:
no process substitution or `/dev/fd` use anywhere in the script,
no early-exiting consumers (`grep -q`/`head`/`tail`) piped from tar listings
(the pipefail/SIGPIPE false-negative race), fixture tarballs reproducing the
real artifact's adversarial entry positions, exact-match validation
strictness, immediate rejection of nested/traversal/manifest-less artifact
zips, and verification that extraction layout is validated before manifest
parsing.

## Portability notes for restricted cPanel environments

- The script deliberately avoids Bash **process substitution** (`<(...)`)
  and any `/dev/fd` dependency: restricted shared hosts (CageFS/CloudLinux)
  often lack `/dev/fd`, which breaks those constructs. Manifest parsing
  instead writes Node output to a regular file inside the private work dir
  and reads it back.
- The artifact zip is validated *before* extraction (flat whitelist of
  filenames, no nesting, no traversal) and the extracted layout is verified
  *immediately after* extraction, so layout mismatches fail with accurate
  errors instead of confusing downstream "file not found" cascades.
- `HOME` is canonicalized to an absolute path at startup; the script fails
  fast if no usable home directory can be determined (can happen in cron or
  restricted shells).
- Required-file validation never pipes `tar` output into `grep -q`: under
  `pipefail` that is a race (grep exits at the first match, tar dies of
  SIGPIPE, the pipeline falsely reports failure). Each tarball is listed
  exactly once into a regular file and matched with `grep -Fx` — exact
  fixed-string line matching, no regex ambiguity, no SIGPIPE, and roughly
  4x faster than re-decompressing each tarball per required file.
