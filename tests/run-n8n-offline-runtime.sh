#!/usr/bin/env bash
# Disposable actual n8n runtime. No credentials, published ports, or network.
set -euo pipefail
cd "$(dirname "$0")/.."
image=docker.n8n.io/n8nio/n8n:2.50.11@sha256:7c7e05379833719a0956c63d4c729420cb47e872614557df03521b81c0ab0fa5
tmp="$(mktemp -d)"
volume="henvalt-n8n-test-${RANDOM}-$$"
cleanup(){ docker volume rm -f "$volume" >/dev/null 2>&1 || true; rm -rf "$tmp"; }
trap cleanup EXIT
chmod 755 "$tmp"
node tests/build-n8n-runtime-fixtures.mjs "$tmp"
chmod -R a+rX "$tmp"
docker pull "$image"
docker volume create "$volume" >/dev/null
run(){ docker run --rm --network none --cap-drop ALL --security-opt no-new-privileges \
 -e N8N_DIAGNOSTICS_ENABLED=false -e N8N_VERSION_NOTIFICATIONS_ENABLED=false \
 -e N8N_TEMPLATES_ENABLED=false -e N8N_RUNNERS_ENABLED=true \
 -e N8N_RUNNERS_MODE=internal -e N8N_LOG_LEVEL=info \
 -e EXECUTIONS_DATA_SAVE_ON_SUCCESS=all -e EXECUTIONS_DATA_SAVE_ON_ERROR=all \
 -e EXECUTIONS_DATA_SAVE_MANUAL_EXECUTIONS=true \
 -v "$volume:/home/node/.n8n" -v "$tmp:/fixture:ro" "$image" "$@"; }
run --version
# Import the unchanged, inactive candidates separately from the fixture graphs.
# Never execute the full graphs: their database/network adapters are absent.
run import:workflow --separate --input=/fixture
while IFS= read -r id; do
 [[ -n "$id" ]] || continue
 result="$(run execute --id="$id" --rawOutput 2>&1)" || { printf '%s\n' "$result"; exit 1; }
 if ! printf '%s\n' "$result" | node tests/assert-n8n-runtime-result.mjs "$id"; then
   printf '%s\n' "$result"; echo "Missing successful terminal runtime result: $id" >&2; exit 1
 fi
 echo "PASS actual n8n engine: $id"
done < "$tmp/runtime-ids.txt"
