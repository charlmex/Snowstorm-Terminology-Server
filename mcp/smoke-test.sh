#!/usr/bin/env bash
# CI only: runs the freshly built image the way the Helm chart does (a
# non-root UID the image doesn't know, read-only root filesystem, writable
# /tmp only) and checks it serves MCP. No Snowstorm is needed: tools/list
# doesn't call the backend.
set -euo pipefail
IMAGE="$1"
NAME=snowstorm-mcp-smoke

cleanup() { docker rm -f "$NAME" >/dev/null 2>&1 || true; }
trap cleanup EXIT

docker run -d --name "$NAME" -p 8000:8000 \
  --user 10001:10001 --read-only --tmpfs /tmp \
  --cap-drop ALL --security-opt no-new-privileges \
  -e PYTHONDONTWRITEBYTECODE=1 \
  "$IMAGE" snowstorm-mcp-server --transport streamable-http >/dev/null

for _ in $(seq 1 30); do
  curl -sf -o /dev/null http://localhost:8000/favicon.ico && break
  sleep 1
done
curl -sf -o /dev/null http://localhost:8000/favicon.ico || { docker logs "$NAME"; exit 1; }
echo "--- /favicon.ico answers (the chart's probe)"

body='{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientInfo":{"name":"ci","version":"1"},"io.modelcontextprotocol/clientCapabilities":{}}}}'
out=$(curl -sf -X POST http://localhost:8000/mcp \
  -H 'Accept: application/json, text/event-stream' \
  -H 'Content-Type: application/json' \
  -H 'MCP-Protocol-Version: 2026-07-28' \
  -H 'Mcp-Method: tools/list' \
  -d "$body") || { docker logs "$NAME"; exit 1; }
echo "$out" | grep -q snomed_lookup || { echo "$out"; docker logs "$NAME"; exit 1; }
echo "--- tools/list returns the SNOMED CT tools"

code=$(curl -s -o /dev/null -w '%{http_code}' http://localhost:8000/mcp)
[ "$code" = 405 ] || { echo "GET /mcp returned $code, expected 405"; exit 1; }
echo "--- GET /mcp is refused (405)"
echo "MCP image smoke test passed"
