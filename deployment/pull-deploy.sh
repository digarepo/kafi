#!/usr/bin/env bash
# pull-deploy.sh — pull-based deployment for shared cPanel hosting.
#
# Downloads a verified deployment artifact from GitHub Actions over outbound
# HTTPS (no inbound SSH needed), validates it, backs up the current apps,
# deploys, restarts Passenger, runs health checks, and rolls back on failure.
#
# Environments are strictly isolated: separate artifact names, application
# directories, state files, backups, logs and locks. Staging artifacts come
# only from dev builds, production artifacts only from main builds, and the
# two can never cross-deploy. Production requires explicit --env production;
# omitting --env always means staging (backward compatible).
#
# Requires only: bash, curl, tar, gzip, unzip, sha256sum, flock, awk, sed,
# grep, find and the cPanel account's Node.js (v24+, used for JSON parsing).
# No jq, no GitHub CLI, no root, no docker.
#
# Configuration (all optional overrides, mainly for testing):
#   KAFI_REPO           owner/repo                    (default: digarepo/kafi)
#   KAFI_API_BASE       GitHub API base               (default: https://api.github.com)
#   KAFI_HOME           base home directory           (default: $HOME)
#   KAFI_WEB_DIR        web app dir under KAFI_HOME   (default: per environment)
#   KAFI_ADMIN_DIR      admin app dir                 (default: per environment)
#   KAFI_API_DIR        api app dir                   (default: per environment)
#   KAFI_WEB_URL        health check URL              (default: per environment)
#   KAFI_ADMIN_URL      health check URL              (default: per environment)
#   KAFI_API_HEALTH_URL health check URL              (default: per environment)
#   GITHUB_TOKEN        read-only token (or use the token file below)
#   KAFI_TOKEN_FILE     token file path               (default: $KAFI_HOME/.config/kafi-deploy/token)

set -euo pipefail

# --------------------------------------------------------------------------
# Environment selection — must happen before configuration, because nearly
# everything (dirs, urls, artifact names, state) is derived from it.
# --------------------------------------------------------------------------
ENV_NAME="${KAFI_ENV:-staging}"
# Pre-scan arguments for an explicit --env (full parsing happens later).
_prev=""
for _arg in "$@"; do
  if [ "$_prev" = "--env" ]; then ENV_NAME="$_arg"; fi
  _prev="$_arg"
done
unset _prev _arg
case "$ENV_NAME" in
  staging|production) ;;
  *)
    echo "pull-deploy: invalid environment '$ENV_NAME' — must be 'staging' or 'production'" >&2
    exit 2 ;;
esac

# --------------------------------------------------------------------------
# Configuration
# --------------------------------------------------------------------------
REPO="${KAFI_REPO:-digarepo/kafi}"
API_BASE="${KAFI_API_BASE:-https://api.github.com}"
EXPECTED_FORMAT_VERSION=1

# Per-environment authoritative configuration. Mirrors the SSH-based
# deploy-staging.yml / deploy-production.yml caller inputs exactly.
case "$ENV_NAME" in
  staging)
    WORKFLOW_FILE="prepare-staging-artifacts.yml"
    ARTIFACT_NAME="kafi-staging-deploy"
    EXPECTED_ENVIRONMENT="staging"
    REQUIRED_BRANCH="dev"
    DEF_WEB_DIR="staging.kafitour.com"
    DEF_ADMIN_DIR="staging-admin.kafitour.com"
    DEF_API_DIR="staging-api.kafitour.com"
    DEF_WEB_URL="https://staging.kafitour.com/"
    DEF_ADMIN_URL="https://staging-admin.kafitour.com/"
    DEF_API_HEALTH_URL="https://staging-api.kafitour.com/api/health"
    ;;
  production)
    WORKFLOW_FILE="prepare-production-artifacts.yml"
    ARTIFACT_NAME="kafi-production-deploy"
    EXPECTED_ENVIRONMENT="production"
    REQUIRED_BRANCH="main"
    DEF_WEB_DIR="kafitour.com"
    DEF_ADMIN_DIR="admin.kafitour.com"
    DEF_API_DIR="api.kafitour.com"
    DEF_WEB_URL="https://kafitour.com/"
    DEF_ADMIN_URL="https://admin.kafitour.com/"
    DEF_API_HEALTH_URL="https://api.kafitour.com/api/health"
    ;;
esac

HOME_BASE="${KAFI_HOME:-${HOME:-}}"

# Resolve HOME_BASE to an absolute path. Restricted hosting shells (cron,
# CageFS, some cPanel terminals) may invoke this script with a relative or
# empty HOME; every downstream path is derived from this, so fail fast here.
if [ -z "$HOME_BASE" ]; then
  echo "pull-deploy: neither KAFI_HOME nor HOME is set — cannot determine home directory" >&2
  exit 1
fi
case "$HOME_BASE" in
  /*) : ;; # already absolute
  *)
    if [ -d "$HOME_BASE" ]; then
      HOME_BASE="$(cd "$HOME_BASE" && pwd)"
    else
      echo "pull-deploy: home directory '$HOME_BASE' is not absolute and does not exist" >&2
      exit 1
    fi ;;
esac

WEB_DIR_NAME="${KAFI_WEB_DIR:-$DEF_WEB_DIR}"
ADMIN_DIR_NAME="${KAFI_ADMIN_DIR:-$DEF_ADMIN_DIR}"
API_DIR_NAME="${KAFI_API_DIR:-$DEF_API_DIR}"
WEB_URL="${KAFI_WEB_URL:-$DEF_WEB_URL}"
ADMIN_URL="${KAFI_ADMIN_URL:-$DEF_ADMIN_URL}"
API_HEALTH_URL="${KAFI_API_HEALTH_URL:-$DEF_API_HEALTH_URL}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
JSON_HELPER="${KAFI_JSON_HELPER:-$SCRIPT_DIR/pull-json.js}"

STATE_DIR="$HOME_BASE/deploy-state"
LOG_DIR="$HOME_BASE/deploy-logs"
# Backups are isolated per environment: a staging rollback must never be
# able to pick up a production backup or vice versa.
BACKUP_DIR="$HOME_BASE/deploy-backups/$ENV_NAME"
LOCK_FILE="$STATE_DIR/pull-deploy-$ENV_NAME.lock"
BACKUP_GENERATIONS=2

# --------------------------------------------------------------------------
# Logging
# --------------------------------------------------------------------------
TS="$(date -u +%Y%m%d-%H%M%S)"
LOG_FILE=""
log() {
  local line="[$(date -u +%H:%M:%S)] $*"
  echo "$line"
  [ -n "$LOG_FILE" ] && echo "$line" >> "$LOG_FILE" || true
}
die() {
  log "ERROR: $*"
  exit 1
}

# --------------------------------------------------------------------------
# Usage
# --------------------------------------------------------------------------
usage() {
  cat <<USAGE
Usage: pull-deploy.sh [--env ENV] (--run-id N | --sha SHA) [--dry-run]
       pull-deploy.sh [--env ENV] --rollback [BACKUP_TIMESTAMP]
       pull-deploy.sh --help

Options:
  --env ENV      Target environment: staging (default) or production.
                 Production must be selected explicitly. Environments are
                 fully isolated: artifacts, app directories, state, backups,
                 logs and locks never mix.
  --run-id N     Deploy the artifact from a specific successful workflow run
                 ('Prepare Staging Artifacts' / 'Prepare Production Artifacts',
                 depending on the environment).
  --sha SHA      Find the most recent successful build for this commit SHA
                 and deploy it. Staging builds come from dev, production
                 builds from main — anything else is rejected.
  --rollback     Restore the most recent backup OF THIS ENVIRONMENT (or the
                 one named by BACKUP_TIMESTAMP, e.g. 20261226-101500) into
                 the app directories and restart the apps. Does not download
                 anything.
  --dry-run      Download and fully validate the artifact but do not modify
                 any application directory.
  --help         Show this help.

Examples:
  pull-deploy.sh --run-id 52513134456                     # staging (default)
  pull-deploy.sh --env production --run-id 52777777777    # production
  pull-deploy.sh --env production --run-id 52777777777 --dry-run
  pull-deploy.sh --env production --rollback              # undo last production deploy
USAGE
}

# --------------------------------------------------------------------------
# Argument parsing
# --------------------------------------------------------------------------
RUN_ID=""
SHA=""
DRY_RUN=false
ROLLBACK=false
ROLLBACK_TS=""
EXPLICIT_ENV=false
while [ $# -gt 0 ]; do
  case "$1" in
    --env) _ev="${2:?--env requires a value}"
      case "$_ev" in staging|production) ;; *)
        echo "pull-deploy: invalid environment '$_ev' — must be 'staging' or 'production'" >&2; exit 2 ;; esac
      [ "$_ev" = "$ENV_NAME" ] || die "--env $_ev conflicts with KAFI_ENV=$ENV_NAME"
      EXPLICIT_ENV=true; shift 2 ;;
    --run-id) RUN_ID="${2:?--run-id requires a value}"; shift 2 ;;
    --sha) SHA="${2:?--sha requires a value}"; shift 2 ;;
    --dry-run) DRY_RUN=true; shift ;;
    --rollback) ROLLBACK=true; shift
      if [ $# -gt 0 ] && [[ "$1" != --* ]]; then ROLLBACK_TS="$1"; shift; fi ;;
    --help|-h) usage; exit 0 ;;
    *) echo "Unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
done

# Production must be an explicit, deliberate choice — never a default, an
# environment variable alone, or a forgotten flag. KAFI_ENV exists only for
# the test harness; real production use must pass --env production.
if [ "$ENV_NAME" = "production" ] && ! $EXPLICIT_ENV && [ -z "${KAFI_ENV:-}" ]; then
  die "Production deployment requires explicit '--env production'"
fi

if $ROLLBACK; then
  [ -z "$RUN_ID" ] && [ -z "$SHA" ] || die "--rollback cannot be combined with --run-id/--sha"
elif [ -z "$RUN_ID" ] && [ -z "$SHA" ]; then
  usage >&2
  exit 2
fi

# --------------------------------------------------------------------------
# Preconditions
# --------------------------------------------------------------------------
check_tools() {
  local missing=""
  for tool in curl tar gzip unzip awk sed grep date mktemp find; do
    command -v "$tool" >/dev/null 2>&1 || missing="$missing $tool"
  done
  if ! command -v sha256sum >/dev/null 2>&1 && ! command -v shasum >/dev/null 2>&1; then
    missing="$missing sha256sum"
  fi
  if ! command -v node >/dev/null 2>&1; then
    missing="$missing node"
  fi
  [ -z "$missing" ] || die "Missing required tools:$missing — install or contact hosting support"
  [ -f "$JSON_HELPER" ] || die "JSON helper $JSON_HELPER not found — keep pull-json.js next to pull-deploy.sh"
}

# sha256 helper — sha256sum on Linux (cPanel), shasum on macOS/BSD
sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | cut -d' ' -f1
  else
    shasum -a 256 "$1" | cut -d' ' -f1
  fi
}

load_token() {
  if [ -n "${GITHUB_TOKEN:-}" ]; then
    TOKEN="$GITHUB_TOKEN"
    return
  fi
  local token_file="${KAFI_TOKEN_FILE:-$HOME_BASE/.config/kafi-deploy/token}"
  [ -f "$token_file" ] || die "No token: set GITHUB_TOKEN or create $token_file (see deployment/pull-deploy.md)"
  TOKEN="$(head -n1 "$token_file" | tr -d '[:space:]')"
  [ -n "$TOKEN" ] || die "Token file $token_file is empty"
}

# curl wrapper: uses a config file for the Authorization header so the token
# never appears in the process list. TLS verification is always on.
setup_curl_config() {
  CURL_CONFIG="$(mktemp "$WORK_DIR/curl-config.XXXXXX")"
  chmod 600 "$CURL_CONFIG"
  cat > "$CURL_CONFIG" <<EOF
header = "Authorization: Bearer $TOKEN"
header = "Accept: application/vnd.github+json"
header = "X-GitHub-Api-Version: 2022-11-28"
fail
silent
show-error
location
proto-redir = "=https"
EOF
}
api_curl() {
  curl --config "$CURL_CONFIG" "$@"
}

# --------------------------------------------------------------------------
# Locking — flock on a persistent fd where available (cPanel has it; released
# automatically on process exit, so no stale locks). Falls back to atomic
# mkdir on systems without flock.
# --------------------------------------------------------------------------
USE_FLOCK=false
command -v flock >/dev/null 2>&1 && USE_FLOCK=true
LOCKDIR_ACTIVE=false

acquire_lock() {
  mkdir -p "$STATE_DIR"
  if $USE_FLOCK; then
    exec 9>"$LOCK_FILE"
    if ! flock -n 9; then
      die "Another pull deployment is already running (lock: $LOCK_FILE)"
    fi
    echo "$$ $TS" >&9
  else
    if ! mkdir "$LOCK_FILE.d" 2>/dev/null; then
      die "Another pull deployment is already running (lock: $LOCK_FILE.d). If stale, remove that directory."
    fi
    LOCKDIR_ACTIVE=true
    echo "$$ $TS" > "$LOCK_FILE.d/pid"
  fi
}
release_lock() {
  if $USE_FLOCK; then
    flock -u 9 2>/dev/null || true
  elif $LOCKDIR_ACTIVE; then
    rm -rf "$LOCK_FILE.d"
    LOCKDIR_ACTIVE=false
  fi
}

# --------------------------------------------------------------------------
# JSON extraction via the cPanel account's Node.js — see pull-json.js
# --------------------------------------------------------------------------
json_field() {
  # json_field <file> <dotted.path>
  node "$JSON_HELPER" field "$1" "$2" 2>/dev/null
}

# --------------------------------------------------------------------------
# Tarball path safety: reject absolute paths and traversal entries
# --------------------------------------------------------------------------
validate_tarball_paths() {
  local tarball="$1"
  local bad
  # awk consumes the entire listing (so tar can never SIGPIPE) and caps its
  # own output at 5 entries — piping to "head" instead would re-introduce an
  # early-exiting consumer and the same pipefail/SIGPIPE race.
  bad="$(tar -tzf "$tarball" 2>/dev/null | awk '
    /^\// { if (++c <= 5) print; next }
    {
      n = split($0, parts, "/")
      for (i = 1; i <= n; i++) if (parts[i] == "..") { if (++c <= 5) print; next }
    }')"
  [ -z "$bad" ] || die "Unsafe paths in $(basename "$tarball"): $bad"
}

# Zip entry validation: the artifact zip must be flat (files at the root,
# no directories, no absolute paths, no traversal). A nested layout means
# the artifact was packaged differently than this script expects — fail
# immediately with an accurate error instead of a confusing missing-file
# cascade later.
validate_zip_entries() {
  local zip="$1"
  local entries bad
  # unzip -Z1 is zipinfo mode built into unzip itself; fall back to a
  # standalone zipinfo binary if the build lacks it.
  if entries="$(unzip -Z1 "$zip" 2>/dev/null)" && [ -n "$entries" ]; then
    :
  elif entries="$(zipinfo -1 "$zip" 2>/dev/null)" && [ -n "$entries" ]; then
    :
  else
    die "Cannot list entries in artifact zip — file corrupt or unzip too old"
  fi
  # Whitelist: legitimate entries are flat plain filenames (manifest.json,
  # web/admin/api.tar.gz). Anything else — slashes (nesting), dotfiles,
  # traversal, absolute paths — is rejected before extraction.
  bad="$(printf '%s\n' "$entries" | { grep -vE '^[A-Za-z0-9][A-Za-z0-9._-]*$' || true; } | head -n5)"
  [ -z "$bad" ] || die "Unexpected artifact zip layout — entries must be flat files at the archive root:$(printf '%s\n' "$bad" | tr '\n' ' ')"
  printf '%s\n' "$entries" | grep -qx 'manifest.json' || die "Artifact zip has no manifest.json at the archive root — layout mismatch"
}

# After extraction, verify the expected files are actually present before
# doing anything else. Failing here with a precise message prevents the
# misleading downstream errors seen when extraction silently mismatches.
verify_extracted_layout() {
  local dir="$1"
  local missing=""
  [ -f "$dir/manifest.json" ] || missing="$missing manifest.json"
  [ -f "$dir/web.tar.gz" ] || missing="$missing web.tar.gz"
  [ -f "$dir/admin.tar.gz" ] || missing="$missing admin.tar.gz"
  [ -f "$dir/api.tar.gz" ] || missing="$missing api.tar.gz"
  if [ -n "$missing" ]; then
    log "Extracted contents: $(ls -la "$dir" 2>&1 | tr '\n' ' ')"
    die "Artifact extraction incomplete — missing:$missing"
  fi
  log "Extracted layout verified: manifest.json + 3 package tarballs present"
}

# --------------------------------------------------------------------------
# Manifest validation — parsed with Node, values arrive as sanitized
# key=value pairs (see pull-json.js) so nothing executable reaches the shell.
# --------------------------------------------------------------------------
MANIFEST_ENV=""
MANIFEST_REPO=""
MANIFEST_REF=""
# Per-package fields use plain variables (bash 3 compatible).
MF_web_file="" MF_admin_file="" MF_api_file=""
MF_web_sha256="" MF_admin_sha256="" MF_api_sha256=""

parse_manifest() {
  local mf="$1"
  local key val kv
  # Write key=value output to a regular file, then read it back. Process
  # substitution is intentionally not used anywhere in this script: it needs
  # /dev/fd, which is missing in restricted shared-hosting environments.
  kv="$WORK_DIR/manifest-kv.txt"
  if ! node "$JSON_HELPER" manifest "$mf" > "$kv"; then
    die "Failed to parse manifest.json (node exited non-zero — file may be corrupt)"
  fi
  while IFS='=' read -r key val; do
    case "$key" in
      formatVersion) MANIFEST_FORMAT="$val" ;;
      environment) MANIFEST_ENV="$val" ;;
      repository) MANIFEST_REPO="$val" ;;
      sha) MANIFEST_SHA="$val" ;;
      ref) MANIFEST_REF="$val" ;;
      web_file) MF_web_file="$val" ;;
      admin_file) MF_admin_file="$val" ;;
      api_file) MF_api_file="$val" ;;
      web_sha256) MF_web_sha256="$val" ;;
      admin_sha256) MF_admin_sha256="$val" ;;
      api_sha256) MF_api_sha256="$val" ;;
    esac
  done < "$kv"
  rm -f "$kv"
  [ -n "$MANIFEST_ENV" ] || die "Failed to parse manifest.json"
}

manifest_pkg_file() {
  case "$1" in
    web) printf '%s' "$MF_web_file" ;;
    admin) printf '%s' "$MF_admin_file" ;;
    api) printf '%s' "$MF_api_file" ;;
  esac
}

manifest_pkg_sha256() {
  case "$1" in
    web) printf '%s' "$MF_web_sha256" ;;
    admin) printf '%s' "$MF_admin_sha256" ;;
    api) printf '%s' "$MF_api_sha256" ;;
  esac
}

validate_manifest() {
  local mf="$1"
  [ -f "$mf" ] || die "manifest.json missing from artifact"
  parse_manifest "$mf"
  [ "${MANIFEST_FORMAT:-}" = "$EXPECTED_FORMAT_VERSION" ] || die "Unsupported artifact format version: '${MANIFEST_FORMAT:-none}' (expected $EXPECTED_FORMAT_VERSION)"
  [ "$MANIFEST_ENV" = "$EXPECTED_ENVIRONMENT" ] || die "Artifact environment is '$MANIFEST_ENV', not '$EXPECTED_ENVIRONMENT' — refusing to deploy (staging artifacts must never reach production)"
  [ -n "${MANIFEST_SHA:-}" ] || die "Manifest has no commit sha"
  [ "$MANIFEST_REPO" = "$REPO" ] || die "Manifest repository '$MANIFEST_REPO' does not match '$REPO'"
  # Branch provenance is part of environment isolation: staging artifacts may
  # only be built from dev, production artifacts only from main. An artifact
  # built from any other ref can never be deployed, even accidentally.
  if [ "$MANIFEST_REF" != "$REQUIRED_BRANCH" ]; then
    die "Artifact was built from ref '$MANIFEST_REF', but $ENV_NAME artifacts must originate from '$REQUIRED_BRANCH' — refusing to deploy"
  fi
  log "Manifest valid: env=$MANIFEST_ENV sha=${MANIFEST_SHA:0:8} ref=$MANIFEST_REF format=v$MANIFEST_FORMAT"
}

verify_checksums() {
  local dir="$1"
  for pkg in web admin api; do
    local file expected actual
    file="$(manifest_pkg_file "$pkg")"
    expected="$(manifest_pkg_sha256 "$pkg")"
    [ -n "$file" ] && [ -n "$expected" ] || die "Manifest missing $pkg package entry"
    [ -f "$dir/$file" ] || die "Package file $file missing from artifact"
    actual="$(sha256_of "$dir/$file")"
    [ "$actual" = "$expected" ] || die "Checksum mismatch for $file — artifact corrupted or tampered"
    log "Checksum ok: $file"
  done
}

# Validate required files inside each package tarball.
#
# Never pipe "tar -tzf" into "grep -q": grep exits the moment it finds a
# match, tar then dies of SIGPIPE while still writing the remaining (tens of
# thousands of) entries, and under pipefail the pipeline reports failure even
# though the entry exists — a false negative that depends on archive size,
# entry position and scheduler timing. Instead, list each tarball exactly
# once into a regular file (also much faster than decompressing a 30MB+
# tarball once per required file) and match against that file: reading a
# regular file cannot SIGPIPE, and grep -Fx does exact fixed-string line
# matching with no regex metacharacter ambiguity.
validate_required_files() {
  local dir="$1"
  local errors=""
  local pkg list

  # check_entry <archive-relative path> <label used in error output>
  check_entry() {
    grep -Fxq -- "$1" "$list" || errors="$errors $pkg:$2"
  }

  for pkg in web admin api; do
    list="$WORK_DIR/$pkg.entries"
    if ! tar -tzf "$dir/$pkg.tar.gz" > "$list.raw" 2>/dev/null; then
      die "Cannot list contents of $pkg.tar.gz — archive corrupt or unreadable"
    fi
    # Normalize a leading './' so archives created with different tar
    # invocation styles validate identically. Trailing-slash directory
    # entries and symlink entries appear under their plain path names in
    # tar listings; the checks below target regular files, so neither
    # affects correctness.
    sed 's|^\./||' "$list.raw" > "$list"
    rm -f "$list.raw"

    case "$pkg" in
      web)
        check_entry 'web/build/server/index.js' 'build/server/index.js'
        check_entry 'web/start.cjs' 'start.cjs'
        check_entry 'web/package.json' 'package.json'
        check_entry 'web/node_modules/@kafi/ui/package.json' 'node_modules/@kafi/ui'
        ;;
      admin)
        check_entry 'admin/index.html' 'index.html'
        check_entry 'admin/.htaccess' '.htaccess'
        ;;
      api)
        check_entry 'api/dist/main.js' 'dist/main.js'
        check_entry 'api/start.cjs' 'start.cjs'
        check_entry 'api/node_modules/@nestjs/core/package.json' 'node_modules/@nestjs/core'
        check_entry 'api/node_modules/@kafi/database/package.json' 'node_modules/@kafi/database'
        ;;
    esac
  done

  [ -z "$errors" ] || die "Required files missing from packages:$errors"
  log "Required application files present in all packages"
}

# --------------------------------------------------------------------------
# Backup / restore
# --------------------------------------------------------------------------
BACKUP_PATH=""
backup_apps() {
  local dest="$BACKUP_DIR/$TS"
  BACKUP_PATH="$dest"
  mkdir -p "$dest"
  for dir in "$WEB_DIR_NAME" "$ADMIN_DIR_NAME" "$API_DIR_NAME"; do
    if [ -d "$HOME_BASE/$dir" ]; then
      mkdir -p "$dest/$dir"
      # Copy everything except the Passenger tmp dir and stray tarballs —
      # extraction never deletes files, so tmp/ is re-created in place.
      (cd "$HOME_BASE/$dir" && tar -cf - --exclude='./tmp' --exclude='./*.tar.gz' .) \
        | (mkdir -p "$dest/$dir" && cd "$dest/$dir" && tar -xf -)
      log "Backed up $dir"
    else
      log "Note: $dir does not exist yet — nothing to back up"
    fi
  done
  rotate_backups
}

rotate_backups() {
  [ -d "$BACKUP_DIR" ] || return 0
  # shellcheck disable=SC2012
  ls -1d "$BACKUP_DIR"/2* 2>/dev/null | sort -r | tail -n +$((BACKUP_GENERATIONS + 1)) | while read -r old; do
    log "Rotating old backup $(basename "$old")"
    rm -rf "$old"
  done
}

# Restore fidelity: extraction everywhere in this script is additive, so a
# plain backup-over-live restore would leave behind files INTRODUCED by the
# failed deployment (new routes, new assets, new node_modules) — a rollback
# that is not actually the previous state. Restore therefore first removes
# everything in the target directory except the Passenger tmp/ dir (runtime
# state, re-created anyway), then extracts the backup. The backup includes
# .env and other runtime files captured seconds before the deploy, so the
# restored state is exactly what was live before the deployment started.
restore_backup() {
  local src="$1"
  [ -d "$src" ] || die "Backup $src not found"
  for dir in "$WEB_DIR_NAME" "$ADMIN_DIR_NAME" "$API_DIR_NAME"; do
    if [ -d "$src/$dir" ]; then
      local target="$HOME_BASE/$dir"
      # Paranoia: never mass-delete a path that is not a plain subdirectory
      # of the resolved home base.
      case "$target" in
        "$HOME_BASE"/*/) ;;
        "$HOME_BASE"/*) ;;
        *) die "Refusing to clean suspicious restore target '$target'" ;;
      esac
      [ "$target" != "$HOME_BASE" ] && [ "$target" != "$HOME_BASE/" ] && [ -n "$dir" ] \
        || die "Refusing to clean suspicious restore target '$target'"
      if [ -d "$target" ]; then
        find "$target" -mindepth 1 -maxdepth 1 ! -name tmp -exec rm -rf {} +
      fi
      mkdir -p "$target"
      (cd "$src/$dir" && tar -cf - .) | (cd "$target" && tar -xf -)
      log "Restored $dir from backup (files introduced since backup removed)"
    else
      log "Note: no backup of $dir in $(basename "$src") — target left untouched"
    fi
  done
}

# --------------------------------------------------------------------------
# Deploy (mirrors the apply logic of .github/workflows/deploy.yml)
# --------------------------------------------------------------------------
apply_web() {
  local pkgdir="$1"
  local target="$HOME_BASE/$WEB_DIR_NAME"
  mkdir -p "$target"
  tar -xzf "$pkgdir/web.tar.gz" --strip-components=1 -C "$target"
  rm -f "$target/package-lock.json" "$target/build/client/index.html"
  if ! test -f "$target/build/server/index.js"; then log "web deploy incomplete: build/server/index.js missing"; return 1; fi
  if ! test -d "$target/node_modules/@kafi/ui"; then log "web deploy incomplete: node_modules/@kafi/ui missing"; return 1; fi
  mkdir -p "$target/tmp"
  touch "$target/tmp/restart.txt"
  log "web applied to $WEB_DIR_NAME (Passenger restart signalled)"
}

apply_admin() {
  local pkgdir="$1"
  local target="$HOME_BASE/$ADMIN_DIR_NAME"
  mkdir -p "$target"
  tar -xzf "$pkgdir/admin.tar.gz" --strip-components=1 -C "$target"
  if ! test -f "$target/index.html"; then log "admin deploy incomplete: index.html missing"; return 1; fi
  log "admin applied to $ADMIN_DIR_NAME"
}

apply_api() {
  local pkgdir="$1"
  local target="$HOME_BASE/$API_DIR_NAME"
  mkdir -p "$target"
  tar -xzf "$pkgdir/api.tar.gz" --strip-components=1 -C "$target"
  rm -f "$target/package-lock.json"
  if ! test -f "$target/dist/main.js"; then log "api deploy incomplete: dist/main.js missing"; return 1; fi
  if ! test -d "$target/node_modules/@kafi/database"; then log "api deploy incomplete: node_modules/@kafi/database missing"; return 1; fi
  mkdir -p "$HOME_BASE/storage/documents"
  mkdir -p "$target/tmp"
  touch "$target/tmp/restart.txt"
  log "api applied to $API_DIR_NAME (Passenger restart signalled)"
}

# --------------------------------------------------------------------------
# Health checks
# --------------------------------------------------------------------------
HEALTH_DELAY="${KAFI_HEALTH_DELAY:-5}"
SETTLE_SECONDS="${KAFI_DEPLOY_SETTLE_SECONDS:-5}"
health_check() {
  local name="$1" url="$2" attempts="${3:-10}" delay="$HEALTH_DELAY"
  local i
  for i in $(seq 1 "$attempts"); do
    if curl -fsS -o /dev/null --max-time 15 "$url" 2>/dev/null; then
      log "Health check passed: $name ($url)"
      return 0
    fi
    sleep "$delay"
  done
  log "Health check FAILED: $name ($url) after $attempts attempts"
  return 1
}

run_health_checks() {
  local failed=""
  # Passenger cold-starts can take a while; stagger the checks a little.
  health_check "api" "$API_HEALTH_URL" "${KAFI_HEALTH_ATTEMPTS_API:-12}" || failed="$failed api"
  health_check "web" "$WEB_URL" "${KAFI_HEALTH_ATTEMPTS_WEB:-8}" || failed="$failed web"
  health_check "admin" "$ADMIN_URL" "${KAFI_HEALTH_ATTEMPTS_ADMIN:-6}" || failed="$failed admin"
  [ -z "$failed" ] || return 1
  return 0
}

# --------------------------------------------------------------------------
# Rollback-only mode
# --------------------------------------------------------------------------
do_manual_rollback() {
  local backup
  if [ -n "$ROLLBACK_TS" ]; then
    backup="$BACKUP_DIR/$ROLLBACK_TS"
  else
    backup="$(ls -1d "$BACKUP_DIR"/2* 2>/dev/null | sort -r | head -n1)"
  fi
  [ -n "$backup" ] && [ -d "$backup" ] || die "No backup found to roll back to"
  log "Rolling back to backup $(basename "$backup")"
  restore_backup "$backup"
  touch "$HOME_BASE/$WEB_DIR_NAME/tmp/restart.txt" 2>/dev/null || true
  touch "$HOME_BASE/$API_DIR_NAME/tmp/restart.txt" 2>/dev/null || true
  log "Rollback complete — restart signalled. Verify: $WEB_URL $API_HEALTH_URL"
}

# --------------------------------------------------------------------------
# Main flow
# --------------------------------------------------------------------------
WORK_DIR=""
cleanup() {
  release_lock 2>/dev/null || true
  if [ -n "$WORK_DIR" ] && [ -d "$WORK_DIR" ]; then
    rm -rf "$WORK_DIR"
  fi
  # Never fail — errexit inside an EXIT trap would override the real exit code.
  return 0
}
trap cleanup EXIT

main() {
  check_tools
  mkdir -p "$LOG_DIR"
  LOG_FILE="$LOG_DIR/pull-deploy-$ENV_NAME-$TS.log"
  log "pull-deploy starting (repo=$REPO env=$ENV_NAME)"

  acquire_lock
  log "Lock acquired"

  if $ROLLBACK; then
    do_manual_rollback
    exit 0
  fi

  load_token
  WORK_DIR="$(mktemp -d "$STATE_DIR/pull-deploy-$ENV_NAME-work.XXXXXX")"
  chmod 700 "$WORK_DIR"
  setup_curl_config

  # --- Resolve the workflow run ------------------------------------------
  if [ -z "$RUN_ID" ]; then
    log "Looking up latest successful $ENV_NAME build for sha ${SHA:0:8}…"
    api_curl -o "$WORK_DIR/runs.json" \
      "$API_BASE/repos/$REPO/actions/workflows/$WORKFLOW_FILE/runs?status=success&per_page=30" \
      || die "Failed to query workflow runs (check token and network)"
    RUN_ID="$(node "$JSON_HELPER" runs "$WORK_DIR/runs.json" \
      | awk -v want="$SHA" 'index($2, want) == 1 { print $1; exit }')"
    [ -n "$RUN_ID" ] || die "No successful '$WORKFLOW_FILE' run found for sha $SHA"
  fi
  log "Using workflow run $RUN_ID"

  # --- Verify the run itself ----------------------------------------------
  local conclusion head_sha head_branch
  api_curl -o "$WORK_DIR/run.json" "$API_BASE/repos/$REPO/actions/runs/$RUN_ID" \
    || die "Failed to fetch run $RUN_ID"
  conclusion="$(json_field "$WORK_DIR/run.json" conclusion)"
  head_sha="$(json_field "$WORK_DIR/run.json" head_sha)"
  head_branch="$(json_field "$WORK_DIR/run.json" head_branch)"
  [ "$conclusion" = "success" ] || die "Run $RUN_ID conclusion is '$conclusion', not success"
  [ -n "$head_sha" ] || die "Run $RUN_ID has no head_sha — unexpected API response"
  # Branch provenance, verified server-side as well as in the workflow: the
  # run that produced the artifact must have built the required branch.
  if [ "$head_branch" != "$REQUIRED_BRANCH" ]; then
    die "Run $RUN_ID built branch '$head_branch', but $ENV_NAME artifacts must come from '$REQUIRED_BRANCH' — refusing to deploy"
  fi
  log "Run verified: sha=${head_sha:0:8} branch=$head_branch conclusion=$conclusion"

  # --- Locate the artifact -------------------------------------------------
  local artifact_line artifact_id
  api_curl -o "$WORK_DIR/artifacts.json" \
    "$API_BASE/repos/$REPO/actions/runs/$RUN_ID/artifacts?per_page=100" \
    || die "Failed to list artifacts for run $RUN_ID"
  artifact_line="$(node "$JSON_HELPER" artifacts "$WORK_DIR/artifacts.json" \
    | awk -v n="$ARTIFACT_NAME" '$2 == n { print; exit }')"
  [ -n "$artifact_line" ] || die "Artifact '$ARTIFACT_NAME' not found in run $RUN_ID"
  artifact_id="${artifact_line%% *}"
  log "Downloading artifact $artifact_id ($ARTIFACT_NAME)…"

  # --- Download and extract ------------------------------------------------
  api_curl -o "$WORK_DIR/artifact.zip" \
    "$API_BASE/repos/$REPO/actions/artifacts/$artifact_id/zip" \
    || die "Artifact download failed"
  [ -s "$WORK_DIR/artifact.zip" ] || die "Downloaded artifact is empty"
  validate_zip_entries "$WORK_DIR/artifact.zip"
  mkdir -p "$WORK_DIR/pkg"
  unzip -q "$WORK_DIR/artifact.zip" -d "$WORK_DIR/pkg" || die "Failed to unzip artifact"
  rm -f "$WORK_DIR/artifact.zip"
  log "Artifact extracted"
  verify_extracted_layout "$WORK_DIR/pkg"

  # --- Validate everything before touching live directories -----------------
  validate_manifest "$WORK_DIR/pkg/manifest.json"
  if [ -n "$SHA" ] && [ "${MANIFEST_SHA#"$SHA"}" = "$MANIFEST_SHA" ]; then
    die "Manifest sha $MANIFEST_SHA does not match requested sha $SHA"
  fi
  verify_checksums "$WORK_DIR/pkg"
  for pkg in web admin api; do
    validate_tarball_paths "$WORK_DIR/pkg/$pkg.tar.gz"
  done
  log "Tarball paths safe"
  validate_required_files "$WORK_DIR/pkg"

  if $DRY_RUN; then
    log "Dry run complete — artifact fully valid, no changes made (sha=${MANIFEST_SHA:0:8})"
    exit 0
  fi

  # --- Backup, deploy, verify ----------------------------------------------
  backup_apps

  local deploy_failed=""
  apply_web "$WORK_DIR/pkg" || deploy_failed="web"
  if [ -z "$deploy_failed" ]; then apply_admin "$WORK_DIR/pkg" || deploy_failed="admin"; fi
  if [ -z "$deploy_failed" ]; then apply_api "$WORK_DIR/pkg" || deploy_failed="api"; fi

  if [ -n "$deploy_failed" ]; then
    log "Deployment of $deploy_failed failed — restoring backup"
    restore_backup "$BACKUP_PATH"
    die "Deployment failed and was rolled back"
  fi

  log "Waiting for Passenger cold start before health checks…"
  sleep "$SETTLE_SECONDS"
  if ! run_health_checks; then
    log "Health checks failed — restoring backup"
    restore_backup "$BACKUP_PATH"
    touch "$HOME_BASE/$WEB_DIR_NAME/tmp/restart.txt" 2>/dev/null || true
    touch "$HOME_BASE/$API_DIR_NAME/tmp/restart.txt" 2>/dev/null || true
    die "Deployment rolled back after failed health checks"
  fi

  # --- Record state only after success --------------------------------------
  echo "$head_sha" > "$STATE_DIR/last-sha-$ENV_NAME"
  {
    echo "environment=$ENV_NAME"
    echo "sha=$head_sha"
    echo "run_id=$RUN_ID"
    echo "deployed_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    echo "backup=$(basename "$BACKUP_PATH")"
  } > "$STATE_DIR/last-pull-deploy-$ENV_NAME"
  log "State recorded: sha=${head_sha:0:8}"
  log "Deployment complete — web, admin and api are live (sha=${head_sha:0:8}, backup=$(basename "$BACKUP_PATH"))"
}

main
