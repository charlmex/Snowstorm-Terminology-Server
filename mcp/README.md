# MCP server image

> To use it, see [Ask an LLM about SNOMED CT](../docs/llm-local-lab.md), a local lab with kind, the Helm chart and Open WebUI.

This folder builds the container image for the optional MCP server in the [snowstorm Helm chart](https://github.com/charlmex/helm-charts/tree/main/charts/snowstorm#mcp-server-for-llms) (`mcp.enabled: true`). The server lets LLM clients and agents query SNOMED CT through Snowstorm over the [Model Context Protocol](https://modelcontextprotocol.io).

## Why reuse upstream instead of writing one

SNOMED International maintains [IHTSDO/snowstorm-mcp-server](https://github.com/IHTSDO/snowstorm-mcp-server) (Apache-2.0). It already covers what an LLM needs from a terminology server: concept lookup, search, code validation, subsumption, hierarchy navigation and ECL value-set expansion, across every edition Snowstorm has loaded. It also has the operational parts a home-grown server would have to reinvent: rate limits and result-size guards so an agent can't flood Snowstorm, stateless Streamable HTTP (so it scales without session affinity), Origin and Host validation against DNS rebinding, and JSON logs.

Writing a second server would mean owning all of that and tracking the MCP spec ourselves. Reusing upstream keeps this platform's job to what it is good at: packaging, deploying and securing it.

## Why this folder exists at all

Upstream builds its image into a **private** GHCR package for its own hosting, and doesn't publish to PyPI. So [`mcp-image.yaml`](../.github/workflows/mcp-image.yaml) rebuilds it:

1. Checks out upstream at the exact commit in [`upstream.env`](upstream.env), using upstream's own Dockerfile, which installs the hash-pinned dependencies from its `uv.lock`. Nothing is patched.
2. Runs [`smoke-test.sh`](smoke-test.sh): the image is started the way the chart runs it (an arbitrary non-root UID, read-only root filesystem, no capabilities), and must answer the chart's probe path and an MCP `tools/list` request.
3. On `main` (or a manual run), pushes `ghcr.io/charlmex/snowstorm-mcp-server:<version>-<commit>` for amd64 and arm64.

## Updating

Change `UPSTREAM_REF` (and `VERSION` if upstream's `pyproject.toml` changed it) in `upstream.env` and merge. The workflow fails if `VERSION` doesn't match upstream. Then bump `mcp.image.tag` in the chart.
