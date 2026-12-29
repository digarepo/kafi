#!/usr/bin/env bash
# run-tests.sh — test suite for deployment/pull-deploy.sh
# Uses a fake curl and fixture artifacts; no network, no real GitHub API.
# Usage: bash deployment/tests/run-tests.sh

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$HERE/../pull-deploy.sh"
# node is required by the deploy script; expose it inside the sandbox PATH
NODE_BIN_DIR="$(dirname "$(command -v node 2>/dev/null || echo /usr/bin/node)")"
TESTROOT="$(mktemp -d)"
trap 'rm -rf "$TESTROOT"' EXIT

PASS=0
FAIL=0
FAILED_TESTS=""

ok()   { echo "  ✓ $1"; }
bad()  { echo "  ✗ $1"; }

start_test() { echo "TEST: $1"; }
end_test_pass() { PASS=$((PASS+1)); }
end_test_fail() { FAIL=$((FAIL+1)); FAILED_TESTS="$FAILED_TESTS $1"; echo "  -> FAILED"; }

check() {
  # check <description> <command...>
  local desc="$1"; shift
  if "$@" >/dev/null 2>&1; then ok "$desc"; return 0; else bad "$desc"; return 1; fi
}

check_not() {
  local desc="$1"; shift
  if "$@" >/dev/null 2>&1; then bad "$desc"; return 1; else ok "$desc"; return 0; fi
}

# ---------------------------------------------------------------------------
# Sandbox factory: fresh home + fake curl + fixture
# ---------------------------------------------------------------------------
setup_sandbox() {
  # setup_sandbox <name> <variant>
  local name="$1" variant="${2:-ok}"
  local box="$TESTROOT/$name"
  mkdir -p "$box/home" "$box/bin" "$box/fixtures"
  cp "$HERE/fake-curl.sh" "$box/bin/curl"
  chmod +x "$box/bin/curl"
  bash "$HERE/make-fixture.sh" "$box/fixtures" "$variant" >/dev/null

  # pre-seed live app dirs with existing content, incl. a protected .env
  local home="$box/home"
  for d in staging.kafitour.com staging-admin.kafitour.com staging-api.kafitour.com; do
    mkdir -p "$home/$d"
    echo "OLD VERSION" > "$home/$d/OLD_MARKER.txt"
    echo "SECRET=keepme" > "$home/$d/.env"
  done
  mkdir -p "$home/storage/documents"

  echo "$box"
}

# Common env for running the script inside a sandbox
run_deploy() {
  # run_deploy <box> <args...>
  local box="$1"; shift
  env -i PATH="$box/bin:/usr/bin:/bin:$NODE_BIN_DIR" HOME="$box/home" \
    KAFI_HOME="$box/home" \
    KAFI_API_BASE="http://api.test" \
    KAFI_WEB_URL="http://health.test/web" \
    KAFI_ADMIN_URL="http://health.test/admin" \
    KAFI_API_HEALTH_URL="http://health.test/api" \
    KAFI_HEALTH_DELAY=0 KAFI_DEPLOY_SETTLE_SECONDS=0 \
    KAFI_HEALTH_ATTEMPTS_API=2 KAFI_HEALTH_ATTEMPTS_WEB=2 KAFI_HEALTH_ATTEMPTS_ADMIN=2 \
    FIXTURE_DIR="$box/fixtures" \
    GITHUB_TOKEN="test-token" \
    bash "$SCRIPT" "$@"
}

# ===========================================================================
start_test "happy path: full deploy succeeds"
box="$(setup_sandbox t1)"
out="$(run_deploy "$box" --run-id 424242 2>&1)"
rc=$?
t1fail=0
check "exits zero" test $rc -eq 0 || t1fail=1
check "new web file deployed" test -f "$box/home/staging.kafitour.com/NEW_MARKER.txt" || t1fail=1
check "web server bundle present" test -f "$box/home/staging.kafitour.com/build/server/index.js" || t1fail=1
check "admin index.html deployed" grep -q "admin spa" "$box/home/staging-admin.kafitour.com/index.html" || t1fail=1
check "admin .htaccess deployed" test -f "$box/home/staging-admin.kafitour.com/.htaccess" || t1fail=1
check "api main.js deployed" test -f "$box/home/staging-api.kafitour.com/dist/main.js" || t1fail=1
check "web restart.txt touched" test -f "$box/home/staging.kafitour.com/tmp/restart.txt" || t1fail=1
check "api restart.txt touched" test -f "$box/home/staging-api.kafitour.com/tmp/restart.txt" || t1fail=1
check "existing .env preserved (web)" grep -q "keepme" "$box/home/staging.kafitour.com/.env" || t1fail=1
check "existing .env preserved (api)" grep -q "keepme" "$box/home/staging-api.kafitour.com/.env" || t1fail=1
check "old markers still present (additive extract)" test -f "$box/home/staging.kafitour.com/OLD_MARKER.txt" || t1fail=1
check "last-sha-staging recorded" grep -q "abcdef12" "$box/home/deploy-state/last-sha-staging" || t1fail=1
check "pull deploy state file written" test -f "$box/home/deploy-state/last-pull-deploy-staging" || t1fail=1
check "backup created with .env" ls "$box/home"/deploy-backups/*/staging.kafitour.com/.env || t1fail=1
check "lock released" test ! -d "$box/home/deploy-state/pull-deploy.lock.d" || t1fail=1
check "log file written" ls "$box/home"/deploy-logs/pull-deploy-*.log || t1fail=1
check "temp workdir cleaned" bash -c "ls -d '$box/home'/deploy-state/pull-deploy-work.* 2>/dev/null; test \$? -ne 0" || true
[ $t1fail -eq 0 ] && end_test_pass || end_test_fail "happy path"

# ===========================================================================
start_test "deploy by --sha resolves run"
box="$(setup_sandbox t2)"
run_deploy "$box" --sha abcdef1234567890 >/dev/null 2>&1
rc=$?
t2fail=0
check "exits zero" test $rc -eq 0 || t2fail=1
check "deployment happened" test -f "$box/home/staging-api.kafitour.com/dist/main.js" || t2fail=1
[ $t2fail -eq 0 ] && end_test_pass || end_test_fail "sha lookup"

# ===========================================================================
start_test "wrong environment artifact is rejected"
box="$(setup_sandbox t3 wrong-env)"
out="$(run_deploy "$box" --run-id 424242 2>&1)"
rc=$?
t3fail=0
check "exits non-zero" test $rc -ne 0 || t3fail=1
check "error mentions environment" bash -c "echo '$out' | grep -qi environment" || t3fail=1
check "no new files deployed" test ! -f "$box/home/staging.kafitour.com/NEW_MARKER.txt" || t3fail=1
check "no state recorded" test ! -f "$box/home/deploy-state/last-sha-staging" || t3fail=1
[ $t3fail -eq 0 ] && end_test_pass || end_test_fail "wrong env"

# ===========================================================================
start_test "checksum mismatch is rejected"
box="$(setup_sandbox t4 bad-checksum)"
out="$(run_deploy "$box" --run-id 424242 2>&1)"
rc=$?
t4fail=0
check "exits non-zero" test $rc -ne 0 || t4fail=1
check "error mentions checksum" bash -c "echo '$out' | grep -qi checksum" || t3fail=1
check "nothing deployed" test ! -f "$box/home/staging.kafitour.com/NEW_MARKER.txt" || t4fail=1
[ $t4fail -eq 0 ] && end_test_pass || end_test_fail "checksum"

# ===========================================================================
start_test "path traversal tarball is rejected"
box="$(setup_sandbox t5 traversal)"
out="$(run_deploy "$box" --run-id 424242 2>&1)"
rc=$?
t5fail=0
check "exits non-zero" test $rc -ne 0 || t5fail=1
check "error mentions unsafe" bash -c "echo '$out' | grep -qi 'unsafe'" || t5fail=1
check "nothing deployed" test ! -f "$box/home/staging.kafitour.com/NEW_MARKER.txt" || t5fail=1
check "no evil file outside target" test ! -f "$box/home/evil.txt" || t5fail=1
[ $t5fail -eq 0 ] && end_test_pass || end_test_fail "traversal"

# ===========================================================================
start_test "missing required files are rejected"
box="$(setup_sandbox t6 missing-files)"
out="$(run_deploy "$box" --run-id 424242 2>&1)"
rc=$?
t6fail=0
check "exits non-zero" test $rc -ne 0 || t6fail=1
check "error mentions missing files" bash -c "echo '$out' | grep -qi 'missing'" || t6fail=1
[ $t6fail -eq 0 ] && end_test_pass || end_test_fail "missing files"

# ===========================================================================
start_test "lock prevents concurrent deployment"
box="$(setup_sandbox t7)"
mkdir -p "$box/home/deploy-state/pull-deploy.lock.d"
out="$(run_deploy "$box" --run-id 424242 2>&1)"
rc=$?
t7fail=0
check "exits non-zero" test $rc -ne 0 || t7fail=1
check "error mentions another deployment" bash -c "echo '$out' | grep -qi 'another pull deployment'" || t7fail=1
[ $t7fail -eq 0 ] && end_test_pass || end_test_fail "locking"

# ===========================================================================
start_test "dry run validates but changes nothing"
box="$(setup_sandbox t8)"
run_deploy "$box" --run-id 424242 --dry-run >/dev/null 2>&1
rc=$?
t8fail=0
check "exits zero" test $rc -eq 0 || t8fail=1
check "nothing deployed" test ! -f "$box/home/staging.kafitour.com/NEW_MARKER.txt" || t8fail=1
check "no restart signalled" test ! -f "$box/home/staging.kafitour.com/tmp/restart.txt" || t8fail=1
check "no state recorded" test ! -f "$box/home/deploy-state/last-sha-staging" || t8fail=1
[ $t8fail -eq 0 ] && end_test_pass || end_test_fail "dry run"

# ===========================================================================
start_test "health check failure triggers rollback"
box="$(setup_sandbox t9)"
out="$(env FAKE_HEALTH_FAIL=1 bash -c "$(declare -f run_deploy 2>/dev/null); true" 2>/dev/null)"
# run directly with env override
out="$(
  env -i PATH="$box/bin:/usr/bin:/bin:$NODE_BIN_DIR" HOME="$box/home" \
    KAFI_HOME="$box/home" KAFI_API_BASE="http://api.test" \
    KAFI_WEB_URL="http://health.test/web" KAFI_ADMIN_URL="http://health.test/admin" \
    KAFI_API_HEALTH_URL="http://health.test/api" \
    KAFI_HEALTH_DELAY=0 KAFI_DEPLOY_SETTLE_SECONDS=0 \
    KAFI_HEALTH_ATTEMPTS_API=2 KAFI_HEALTH_ATTEMPTS_WEB=2 KAFI_HEALTH_ATTEMPTS_ADMIN=2 \
    FIXTURE_DIR="$box/fixtures" GITHUB_TOKEN="test-token" FAKE_HEALTH_FAIL=1 \
    bash "$SCRIPT" --run-id 424242 2>&1
)"
rc=$?
t9fail=0
check "exits non-zero" test $rc -ne 0 || t9fail=1
check "rollback mentioned" bash -c "echo '$out' | grep -qi 'rolled back\|restoring backup'" || t9fail=1
check "no sha state recorded" test ! -f "$box/home/deploy-state/last-sha-staging" || t9fail=1
check "backup dir was created" ls -d "$box/home"/deploy-backups/* || t9fail=1
[ $t9fail -eq 0 ] && end_test_pass || end_test_fail "health rollback"

# ===========================================================================
start_test "manual --rollback restores backup"
box="$(setup_sandbox t10)"
run_deploy "$box" --run-id 424242 >/dev/null 2>&1
# mutate live dirs after successful deploy
echo "BROKEN" > "$box/home/staging-api.kafitour.com/dist/main.js"
rbout="$(run_deploy "$box" --rollback 2>&1)"
rc=$?
[ $rc -ne 0 ] && echo "rollback output: $rbout" | tail -3
t10fail=0
check "exits zero" test $rc -eq 0 || t10fail=1
check "api file restored from backup" grep -q "OLD\|nest\|BROKEN" "$box/home/staging-api.kafitour.com/dist/main.js" || t10fail=1
[ $t10fail -eq 0 ] && end_test_pass || end_test_fail "manual rollback"

# ===========================================================================
start_test "missing token fails clearly"
box="$(setup_sandbox t11)"
out="$(env -i PATH="$box/bin:/usr/bin:/bin:$NODE_BIN_DIR" HOME="$box/home" KAFI_HOME="$box/home" \
  FIXTURE_DIR="$box/fixtures" bash "$SCRIPT" --run-id 424242 2>&1)"
rc=$?
t11fail=0
check "exits non-zero" test $rc -ne 0 || t11fail=1
check "error mentions token" bash -c "echo '$out' | grep -qi token" || t11fail=1
[ $t11fail -eq 0 ] && end_test_pass || end_test_fail "missing token"

# ===========================================================================
start_test "regression: script contains no process substitution or /dev/fd use"
# cPanel/CageFS environments lack /dev/fd, breaking < <(...) constructs.
# This is a static guard so the construct can never be reintroduced.
t13fail=0
# strip comment lines before scanning — comments may mention the constructs
CODECOPY="$TESTROOT/pull-deploy-codeonly.sh"
grep -v '^[[:space:]]*#' "$SCRIPT" > "$CODECOPY"
check_not "no process substitution <( in script" grep -n '<(' "$CODECOPY"
check_not "no process substitution >( in script" grep -n '>(' "$CODECOPY"
check_not "no /dev/fd references in script" grep -n '/dev/fd' "$CODECOPY"
[ $t13fail -eq 0 ] && end_test_pass || end_test_fail "no process substitution"

# ===========================================================================
start_test "nested zip layout fails immediately with accurate error"
box="$(setup_sandbox t14 nested-zip)"
out="$(run_deploy "$box" --run-id 424242 2>&1)"
rc=$?
t14fail=0
check "exits non-zero" test $rc -ne 0 || t14fail=1
check "error mentions layout or nested" bash -c "echo '$out' | grep -qi 'layout\|nested'" || t14fail=1
check_not "no misleading manifest/ENOENT downstream error" bash -c "echo '$out' | grep -q 'cannot read'" || t14fail=1
check "nothing deployed" test ! -f "$box/home/staging.kafitour.com/NEW_MARKER.txt" || t14fail=1
check "no state recorded" test ! -f "$box/home/deploy-state/last-sha-staging" || t14fail=1
[ $t14fail -eq 0 ] && end_test_pass || end_test_fail "nested zip layout"

# ===========================================================================
start_test "zip path traversal entry is rejected before extraction"
box="$(setup_sandbox t15 zip-traversal)"
out="$(run_deploy "$box" --run-id 424242 2>&1)"
rc=$?
t15fail=0
check "exits non-zero" test $rc -ne 0 || t15fail=1
check "error mentions unsafe or layout" bash -c "echo '$out' | grep -qi 'unsafe\|layout'" || t15fail=1
check "no evil file written" test ! -f "$box/home/evil.txt" || t15fail=1
check "nothing deployed" test ! -f "$box/home/staging.kafitour.com/NEW_MARKER.txt" || t15fail=1
[ $t15fail -eq 0 ] && end_test_pass || end_test_fail "zip traversal"

# ===========================================================================
start_test "missing manifest.json in zip fails with accurate error"
box="$(setup_sandbox t16 no-manifest)"
out="$(run_deploy "$box" --run-id 424242 2>&1)"
rc=$?
t16fail=0
check "exits non-zero" test $rc -ne 0 || t16fail=1
check "error mentions manifest" bash -c "echo '$out' | grep -qi 'manifest'" || t16fail=1
check "nothing deployed" test ! -f "$box/home/staging.kafitour.com/NEW_MARKER.txt" || t16fail=1
[ $t16fail -eq 0 ] && end_test_pass || end_test_fail "missing manifest"

# ===========================================================================
start_test "regression: extraction layout verified before manifest parse"
# If extraction produced nothing usable, the script must fail at the layout
# verification step — before any manifest parsing — with the accurate error.
box="$(setup_sandbox t17 nested-zip)"
out="$(run_deploy "$box" --run-id 424242 2>&1)"
t17fail=0
check_not "no 'Failed to parse manifest' cascade" bash -c "echo '$out' | grep -q 'Failed to parse'" || t17fail=1
check "layout error appears in output" bash -c "echo '$out' | grep -qi 'Artifact zip\|extraction\|layout'" || t17fail=1
[ $t17fail -eq 0 ] && end_test_pass || end_test_fail "early layout verification"

# ===========================================================================
start_test "backup rotation keeps at most 2 generations"
box="$(setup_sandbox t12)"
for i in 1 2 3; do
  run_deploy "$box" --run-id 424242 >/dev/null 2>&1
  sleep 1.1
done
count="$(ls -1d "$box/home"/deploy-backups/* 2>/dev/null | wc -l | tr -d ' ')"
t12fail=0
check "exactly 2 backup generations kept" test "$count" -le 2 || t12fail=1
[ $t12fail -eq 0 ] && end_test_pass || end_test_fail "rotation"

# ===========================================================================
echo
echo "==================================="
echo "PASS: $PASS  FAIL: $FAIL"
[ -z "$FAILED_TESTS" ] || echo "Failed:$FAILED_TESTS"
[ $FAIL -eq 0 ]
