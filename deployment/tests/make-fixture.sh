#!/usr/bin/env bash
# make-fixture.sh <dest-dir> [variant] [env] [ref]
# Builds a fake deployment artifact (zip) plus the API response fixtures
# needed by the pull-deploy tests.
#   env     staging (default) | production — controls manifest environment,
#           artifact name and default branch
#   ref     branch the artifact was "built" from (default: dev for staging,
#           main for production) — use a wrong value to test branch rejection
# Variants:
#   ok            valid artifact (default)
#   wrong-env     manifest environment is "production"
#   bad-checksum  manifest checksums do not match the tarballs
#   traversal     web.tar.gz contains a ../ path entry
#   missing-files api.tar.gz lacks dist/main.js
#   nested-zip    zip entries live under a subdirectory (layout mismatch)
#   zip-traversal zip contains a ../ path entry
#   no-manifest   valid tarballs but no manifest.json in the zip

set -euo pipefail

DEST="$1"
VARIANT="${2:-ok}"
FIXENV="${3:-staging}"
FIXREF="${4:-}"
if [ -z "$FIXREF" ]; then
  case "$FIXENV" in
    production) FIXREF="main" ;;
    *) FIXREF="dev" ;;
  esac
fi
SHA="abcdef1234567890abcdef1234567890abcdef12"
RUN_ID=424242
ARTIFACT_ID=98765

mkdir -p "$DEST/stage"
STAGE="$DEST/stage"
rm -rf "$STAGE"/*

sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | cut -d' ' -f1
  else
    shasum -a 256 "$1" | cut -d' ' -f1
  fi
}

# --- build package trees ---------------------------------------------------
build_tree() {
  local root="$1"
  rm -rf "$root"
  mkdir -p "$root"

  # web
  mkdir -p "$root/web/build/server" "$root/web/build/client" \
    "$root/web/node_modules/@kafi/ui" "$root/web/tmp" "$root/web/public"
  echo '{"name":"deploy-web"}' > "$root/web/package.json"
  echo '// server bundle' > "$root/web/build/server/index.js"
  echo '// client entry' > "$root/web/build/client/index.js"
  echo '<html>web</html>' > "$root/web/build/client/index.html"
  echo 'require("./server.js")' > "$root/web/start.cjs"
  echo '// express server' > "$root/web/server.js"
  echo '{"name":"@kafi/ui"}' > "$root/web/node_modules/@kafi/ui/package.json"
  echo 'hello web v2' > "$root/web/NEW_MARKER.txt"

  # admin
  mkdir -p "$root/admin/assets"
  echo '<html>admin spa</html>' > "$root/admin/index.html"
  echo 'RewriteEngine On' > "$root/admin/.htaccess"
  echo 'js-bundle' > "$root/admin/assets/app.js"

  # api
  mkdir -p "$root/api/dist" "$root/api/node_modules/@nestjs/core" \
    "$root/api/node_modules/@kafi/database" "$root/api/tmp"
  echo '// nest bundle' > "$root/api/dist/main.js"
  echo 'require("./dist/main.js")' > "$root/api/start.cjs"
  echo '{"name":"deploy-api"}' > "$root/api/package.json"
  echo '{"name":"@nestjs/core"}' > "$root/api/node_modules/@nestjs/core/package.json"
  echo '{"name":"@kafi/database"}' > "$root/api/node_modules/@kafi/database/package.json"
}

# Pack the tree into tarballs whose structure reproduces the real GitHub
# artifact: thousands of entries, with the validated files at the same
# adversarial positions seen in production builds (package.json near the
# start of the listing, start.cjs / dist/main.js near the end). Tiny
# fixtures cannot exercise the pipefail/SIGPIPE failure mode that listin-
# position-dependent validation bugs produce against real 28k-entry archives.
pack_tree() {
  local root="$1" out="$2" variant="${3:-ok}"
  mkdir -p "$out"
  python3 - "$root" "$out" "$variant" <<'PYEOF'
import sys, tarfile, os, io

tree, outdir, variant = sys.argv[1], sys.argv[2], sys.argv[3]

def disk_entries(root, top):
    """arcname -> disk path for every file/dir under <root>/<top>."""
    base = os.path.join(root, top)
    entries = {}
    for dirpath, dirnames, filenames in os.walk(base):
        for name in dirnames + filenames:
            full = os.path.join(dirpath, name)
            arc = os.path.relpath(full, root)
            entries[arc] = full
    return entries

def add_disk(tf, entries, arc):
    tf.add(entries[arc], arcname=arc, recursive=False)

def add_dir(tf, name):
    info = tarfile.TarInfo(name)
    info.type = tarfile.DIRTYPE
    info.mode = 0o755
    tf.addfile(info)

def add_fillers(tf, prefix, start, count):
    for i in range(start, start + count):
        data = ('{"name":"filler-pkg-%05d"}' % i).encode()
        info = tarfile.TarInfo('%s/node_modules/filler-pkg-%05d/package.json' % (prefix, i))
        info.size = len(data)
        info.mode = 0o644
        tf.addfile(info, io.BytesIO(data))

def add_admin_fillers(tf, start, count):
    for i in range(start, start + count):
        data = b'/* filler asset %d */' % i
        info = tarfile.TarInfo('admin/assets/filler-%05d.js' % i)
        info.size = len(data)
        info.mode = 0o644
        tf.addfile(info, io.BytesIO(data))

# --- web.tar.gz: package.json at position 2, build/server/index.js early,
#     @kafi/ui mid-listing, start.cjs second-to-last (real artifact order) ---
web = disk_entries(tree, 'web')
with tarfile.open(os.path.join(outdir, 'web.tar.gz'), 'w:gz') as tf:
    add_dir(tf, 'web')
    add_disk(tf, web, 'web/package.json')
    add_dir(tf, 'web/build')
    add_dir(tf, 'web/build/server')
    add_disk(tf, web, 'web/build/server/index.js')
    add_dir(tf, 'web/build/client')
    for arc in sorted(web):
        if arc.startswith('web/build/client/'):
            add_disk(tf, web, arc)
    add_dir(tf, 'web/node_modules')
    add_fillers(tf, 'web', 0, 1200)
    add_dir(tf, 'web/node_modules/@kafi')
    add_dir(tf, 'web/node_modules/@kafi/ui')
    add_disk(tf, web, 'web/node_modules/@kafi/ui/package.json')
    add_fillers(tf, 'web', 1200, 1200)
    add_dir(tf, 'web/public')
    add_dir(tf, 'web/tmp')
    add_disk(tf, web, 'web/server.js')
    add_disk(tf, web, 'web/NEW_MARKER.txt')
    if variant == 'traversal':
        data = b'evil'
        info = tarfile.TarInfo('web/../../evil.txt')
        info.size = len(data)
        tf.addfile(info, io.BytesIO(data))
    add_disk(tf, web, 'web/start.cjs')
    # one trailing entry so start.cjs is not the literal last line
    add_fillers(tf, 'web', 2400, 1)

# --- admin.tar.gz: index.html early, .htaccess near the end -----------------
admin = disk_entries(tree, 'admin')
with tarfile.open(os.path.join(outdir, 'admin.tar.gz'), 'w:gz') as tf:
    add_dir(tf, 'admin')
    add_disk(tf, admin, 'admin/index.html')
    add_dir(tf, 'admin/assets')
    add_admin_fillers(tf, 0, 140)
    add_disk(tf, admin, 'admin/assets/app.js')
    add_disk(tf, admin, 'admin/.htaccess')

# --- api.tar.gz: deps mid-listing, start.cjs late, dist/main.js near end ----
api = disk_entries(tree, 'api')
with tarfile.open(os.path.join(outdir, 'api.tar.gz'), 'w:gz') as tf:
    add_dir(tf, 'api')
    add_disk(tf, api, 'api/package.json')
    add_dir(tf, 'api/node_modules')
    add_fillers(tf, 'api', 0, 1000)
    if variant != 'missing-files':
        add_dir(tf, 'api/dist')
    add_dir(tf, 'api/node_modules/@nestjs')
    add_dir(tf, 'api/node_modules/@nestjs/core')
    add_disk(tf, api, 'api/node_modules/@nestjs/core/package.json')
    add_fillers(tf, 'api', 1000, 500)
    add_dir(tf, 'api/node_modules/@kafi')
    add_dir(tf, 'api/node_modules/@kafi/database')
    add_disk(tf, api, 'api/node_modules/@kafi/database/package.json')
    add_fillers(tf, 'api', 1500, 400)
    add_dir(tf, 'api/tmp')
    add_disk(tf, api, 'api/start.cjs')
    if variant != 'missing-files':
        add_disk(tf, api, 'api/dist/main.js')
    add_fillers(tf, 'api', 1900, 1)
PYEOF
}

# --- assemble the artifact payload ------------------------------------------
PAYLOAD="$STAGE/payload"
rm -rf "$PAYLOAD"
mkdir -p "$PAYLOAD"

TREE="$STAGE/tree"
build_tree "$TREE"
pack_tree "$TREE" "$PAYLOAD" "$VARIANT"

# --- manifest ----------------------------------------------------------------
ENV="$FIXENV"
# wrong-env: flip the manifest environment to the other one
if [ "$VARIANT" = "wrong-env" ]; then
  case "$FIXENV" in
    production) ENV="staging" ;;
    *) ENV="production" ;;
  esac
fi

web_sum="$(sha256_of "$PAYLOAD/web.tar.gz")"
admin_sum="$(sha256_of "$PAYLOAD/admin.tar.gz")"
api_sum="$(sha256_of "$PAYLOAD/api.tar.gz")"
if [ "$VARIANT" = "bad-checksum" ]; then
  web_sum="0000000000000000000000000000000000000000000000000000000000000000"
fi

cat > "$PAYLOAD/manifest.json" <<EOF
{
  "formatVersion": 1,
  "environment": "$ENV",
  "repository": "digarepo/kafi",
  "sha": "$SHA",
  "ref": "$FIXREF",
  "runId": $RUN_ID,
  "runAttempt": 1,
  "builtAt": "2026-12-26T00:00:00Z",
  "packages": {
    "web":   { "file": "web.tar.gz",   "sha256": "$web_sum",   "bytes": 100 },
    "admin": { "file": "admin.tar.gz", "sha256": "$admin_sum", "bytes": 100 },
    "api":   { "file": "api.tar.gz",   "sha256": "$api_sum",   "bytes": 100 }
  }
}
EOF

# --- zip the artifact ---------------------------------------------------------
rm -f "$DEST/artifact.zip"
case "$VARIANT" in
  nested-zip)
    # entries nested under a subdirectory — not the flat layout the deployer expects
    NEST="$STAGE/nestwrap"
    rm -rf "$NEST"
    mkdir -p "$NEST/deploy-artifacts"
    cp "$PAYLOAD"/* "$NEST/deploy-artifacts/"
    (cd "$NEST" && zip -q -r "$DEST/artifact.zip" deploy-artifacts)
    ;;
  zip-traversal)
    python3 - "$PAYLOAD" "$DEST/artifact.zip" <<'PYZIP'
import sys, zipfile, os
payload, out = sys.argv[1], sys.argv[2]
with zipfile.ZipFile(out, 'w') as zf:
    for name in sorted(os.listdir(payload)):
        zf.write(os.path.join(payload, name), name)
    zf.writestr('../evil.txt', 'evil')
PYZIP
    ;;
  no-manifest)
    rm -f "$PAYLOAD/manifest.json"
    (cd "$PAYLOAD" && zip -q -r "$DEST/artifact.zip" .)
    ;;
  *)
    (cd "$PAYLOAD" && zip -q -r "$DEST/artifact.zip" .)
    ;;
esac

# --- API response fixtures ----------------------------------------------------
cat > "$DEST/run.json" <<EOF
{"id": $RUN_ID, "name": "Prepare Artifacts", "head_branch": "$FIXREF", "head_sha": "$SHA", "status": "completed", "conclusion": "success"}
EOF

cat > "$DEST/runs.json" <<EOF
{"total_count": 1, "workflow_runs": [{"id": $RUN_ID, "name": "Prepare Artifacts", "head_branch": "$FIXREF", "head_sha": "$SHA", "status": "completed", "conclusion": "success"}]}
EOF

cat > "$DEST/artifacts.json" <<EOF
{"total_count": 1, "artifacts": [{"id": $ARTIFACT_ID, "node_id": "x", "name": "kafi-$FIXENV-deploy", "size_in_bytes": 1000, "archive_download_url": "https://api.github.com/repos/digarepo/kafi/actions/artifacts/$ARTIFACT_ID/zip"}]}
EOF

echo "$SHA" > "$DEST/fixture-sha"
echo "$RUN_ID" > "$DEST/fixture-run-id"
echo "fixture built: $VARIANT env=$FIXENV ref=$FIXREF"
