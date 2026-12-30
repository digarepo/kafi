#!/usr/bin/env bash
# fake-curl — test double for curl used by pull-deploy.sh tests.
# Serves fixture API responses and simulates health endpoints.
# Behavior controlled via env:
#   FIXTURE_DIR        directory containing run.json/runs.json/artifacts.json/artifact.zip
#   FAKE_HEALTH_FAIL   if "1", all health-check URLs fail (exit 22)

out=""
url=""
args=("$@")
i=0
while [ $i -lt ${#args[@]} ]; do
  case "${args[$i]}" in
    -o) out="${args[$((i+1))]}"; i=$((i+2)) ;;
    --config|--max-time) i=$((i+2)) ;;
    -*) i=$((i+1)) ;;
    http*) url="${args[$i]}"; i=$((i+1)) ;;
    *) i=$((i+1)) ;;
  esac
done

# Health endpoints (test URLs are under http://health.test/)
if [[ "$url" == http://health.test/* ]]; then
  if [ "${FAKE_HEALTH_FAIL:-0}" = "1" ]; then
    exit 22
  fi
  [ -n "$out" ] && : > "$out"
  exit 0
fi

# GitHub API endpoints
emit() {
  if [ -n "$out" ]; then
    cat "$1" > "$out"
  else
    cat "$1"
  fi
}
case "$url" in
  */actions/workflows/*/runs*)
    emit "$FIXTURE_DIR/runs.json" ;;
  */actions/runs/*/artifacts*)
    emit "$FIXTURE_DIR/artifacts.json" ;;
  */actions/runs/*)
    emit "$FIXTURE_DIR/run.json" ;;
  */actions/artifacts/*/zip)
    if [ -n "$out" ]; then
      cp "$FIXTURE_DIR/artifact.zip" "$out"
    else
      cat "$FIXTURE_DIR/artifact.zip"
    fi ;;
  *)
    echo "fake-curl: unhandled URL: $url" >&2
    exit 1 ;;
esac
