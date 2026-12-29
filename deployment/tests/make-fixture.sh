#!/usr/bin/env bash
# make-fixture.sh <dest-dir> [variant]
# Builds a fake kafi-staging-deploy artifact (zip) plus the API response
# fixtures needed by the pull-deploy tests.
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

pack_tree() {
  local root="$1" out="$2"
  mkdir -p "$out"
  (cd "$root" && tar -czf "$out/web.tar.gz" web)
  (cd "$root" && tar -czf "$out/admin.tar.gz" admin)
  (cd "$root" && tar -czf "$out/api.tar.gz" api)
}

# --- assemble the artifact payload ------------------------------------------
PAYLOAD="$STAGE/payload"
rm -rf "$PAYLOAD"
mkdir -p "$PAYLOAD"

if [ "$VARIANT" = "traversal" ]; then
  # normal admin/api packages, but a web tarball with a path traversal entry
  TREE="$STAGE/tree"
  build_tree "$TREE"
  mkdir -p "$PAYLOAD"
  (cd "$TREE" && tar -czf "$PAYLOAD/admin.tar.gz" admin)
  (cd "$TREE" && tar -czf "$PAYLOAD/api.tar.gz" api)
  python3 - "$TREE" "$PAYLOAD/web.tar.gz" <<'PYEOF'
import sys, tarfile, os
tree, out = sys.argv[1], sys.argv[2]
with tarfile.open(out, 'w:gz') as tf:
    tf.add(os.path.join(tree, 'web'), arcname='web')
    evil = os.path.join(tree, 'evil-src.txt')
    with open(evil, 'w') as f:
        f.write('evil')
    tf.add(evil, arcname='web/../../evil.txt')
PYEOF
else
  TREE="$STAGE/tree"
  build_tree "$TREE"
  if [ "$VARIANT" = "missing-files" ]; then
    rm -f "$TREE/api/dist/main.js"
  fi
  pack_tree "$TREE" "$PAYLOAD"
fi

# --- manifest ----------------------------------------------------------------
ENV="staging"
[ "$VARIANT" = "wrong-env" ] && ENV="production"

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
  "ref": "dev",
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
{"id": $RUN_ID, "name": "Prepare Staging Artifacts", "head_branch": "dev", "head_sha": "$SHA", "status": "completed", "conclusion": "success"}
EOF

cat > "$DEST/runs.json" <<EOF
{"total_count": 1, "workflow_runs": [{"id": $RUN_ID, "name": "Prepare Staging Artifacts", "head_branch": "dev", "head_sha": "$SHA", "status": "completed", "conclusion": "success"}]}
EOF

cat > "$DEST/artifacts.json" <<EOF
{"total_count": 1, "artifacts": [{"id": $ARTIFACT_ID, "node_id": "x", "name": "kafi-staging-deploy", "size_in_bytes": 1000, "archive_download_url": "https://api.github.com/repos/digarepo/kafi/actions/artifacts/$ARTIFACT_ID/zip"}]}
EOF

echo "$SHA" > "$DEST/fixture-sha"
echo "$RUN_ID" > "$DEST/fixture-run-id"
echo "fixture built: $VARIANT"
