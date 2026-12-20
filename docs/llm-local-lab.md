# Ask an LLM about SNOMED CT: a local lab with Snowstorm, MCP and Open WebUI

This guide sets up the whole chain on one laptop: a chat in Open WebUI, a model that calls SNOMED CT tools, and those tools querying your own Snowstorm. At the end you can ask a question like this one and get an answer checked against the terminology instead of from the model's memory:

> **You:** Is 44054006 a kind of diabetes mellitus?
>
> **Model** *(used `snomed_validate_code`, `snomed_subsumes`)*: Yes. 44054006 is *Type 2 diabetes mellitus*, and it is a subtype of 73211009 *Diabetes mellitus*. I checked this in SNOMED CT International Edition (release 20261201). 44054006 exists and is active, and the subsumption check returned "subsumes". So `<<73211009` in ECL includes it.

It was built and tested end to end in December 2026. The gotchas at the end are the ones actually hit along the way.

## How the pieces fit

```mermaid
flowchart LR
    you([You]) --> owui["Open WebUI<br/>(Docker on the laptop)"]
    owui <-->|chat + tool calls| llm["LLM API<br/>(Claude)"]
    owui -->|"MCP, Streamable HTTP<br/>host.docker.internal:8000/mcp"| pf["kubectl port-forward"]
    subgraph kind["kind cluster"]
        mcp["snowstorm-mcp"] --> api["Snowstorm API"] --> es[("Elasticsearch")]
    end
    pf --> mcp
```

- **Snowstorm** has no chat and no LLM. It's a terminology API: REST plus FHIR.
- **The MCP server** ([SNOMED International's](https://github.com/IHTSDO/snowstorm-mcp-server), deployed by the [snowstorm Helm chart](https://github.com/charlmex/helm-charts/tree/main/charts/snowstorm) with `mcp.enabled: true`) turns that API into tools a model can call: look up a concept, search, validate a code, check subsumption, walk the hierarchy, expand ECL.
- **Open WebUI** is the chat front end. Its backend talks to the LLM API and, when the model asks for a tool, calls the MCP server.

## What you need

- A kind cluster and `kubectl`, `helm`, Docker.
- About 7 GiB of free RAM for Snowstorm and Elasticsearch, and 20 GiB of disk.
- A SNOMED CT RF2 release, e.g. `SnomedCT_InternationalRF2_PRODUCTION_20261201T120000Z.zip`, from [MLDS](https://mlds.ihtsdotools.org/) or your national release centre. SNOMED CT is licensed. Use it under your country's affiliate licence.
- An LLM API key whose model supports tool calling. See [Choosing a model](#choosing-a-model).

## 1. Point every terminal at the cluster

If your cluster's kubeconfig isn't the default `~/.kube/config` (a kind cluster created by a Terraform lab, for example), export it in **every** new terminal:

```bash
export KUBECONFIG=~/path/to/your-kind-kubeconfig
kubectl get nodes
```

Without it, `kubectl` and `helm` silently fall back to `http://localhost:8080`, which is where you'll port-forward Snowstorm in step 3. You then get confusing errors from Snowstorm instead of from Kubernetes. See [Gotchas](#gotchas).

## 2. Install Snowstorm with the MCP server

Sized for a laptop but big enough to import the International Edition:

```bash
cat > ~/snowstorm-local.yaml <<'EOF'
snowstorm:
  resources:
    requests: {cpu: 500m, memory: 4Gi}
    limits: {memory: 4Gi}
elasticsearch:
  heapSize: 1536m
  resources:
    requests: {cpu: 500m, memory: 3Gi}
    limits: {memory: 3Gi}
  persistence:
    size: 20Gi
browser:
  enabled: true      # optional: the SNOMED CT browser UI
mcp:
  enabled: true
EOF

helm repo add charlmex https://charlmex.github.io/helm-charts
helm repo update
helm install snowstorm charlmex/snowstorm -n terminology --create-namespace -f ~/snowstorm-local.yaml
kubectl -n terminology get pods -w     # wait for api, es, mcp (and browser) to be Ready
```

## 3. Load SNOMED CT

Imports go straight to the API through a port-forward:

```bash
kubectl -n terminology port-forward svc/snowstorm-api 8080:8080
```

In a second terminal (export `KUBECONFIG` there too):

```bash
# 1. Create an import job; the Location header holds its id.
curl -si -X POST http://localhost:8080/imports \
  -H 'Content-Type: application/json' \
  -d '{"branchPath": "MAIN", "type": "SNAPSHOT", "createCodeSystemVersion": true}' | grep -i location

# 2. Upload the release to that job.
curl -X POST http://localhost:8080/imports/<id>/archive \
  -F file=@SnomedCT_InternationalRF2_PRODUCTION_20261201T120000Z.zip

# 3. Poll until "status": "COMPLETED". The International Edition takes the better part of an hour.
curl -s http://localhost:8080/imports/<id>

# Check: should return Type 2 diabetes mellitus.
curl -s 'http://localhost:8080/fhir/CodeSystem/$lookup?system=http://snomed.info/sct&code=44054006'
```

If you enabled the browser: `kubectl -n terminology port-forward svc/snowstorm-browser 8081:80`, then open http://localhost:8081.

## 4. Expose the MCP server to Docker

```bash
kubectl -n terminology port-forward --address 0.0.0.0 svc/snowstorm-mcp 8000:8000
```

`--address 0.0.0.0` matters on Linux: a container reaches the host through the Docker bridge, not through `127.0.0.1`, so a port-forward bound only to loopback is invisible to it. A port-forward goes through the kubelet, so the chart's NetworkPolicies don't get in the way.

## 5. Run Open WebUI

```bash
docker run -d --name open-webui -p 3000:8080 \
  --add-host=host.docker.internal:host-gateway \
  -v open-webui:/app/backend/data ghcr.io/open-webui/open-webui:main
```

Open http://localhost:3000 and create the admin account. `--add-host` makes `host.docker.internal` work on Linux, as it already does on Docker Desktop.

## 6. Connect the model and the tools

**The model.** Go to Admin Settings → Connections → OpenAI API → **+**:

| Field | Value |
|---|---|
| URL | `https://api.anthropic.com/v1` (Anthropic's OpenAI-compatible endpoint) |
| Key | Your Claude API key, from the Claude Console |
| Model | `claude-opus-5-5`, or a cheaper one, see below |

**The tools.** Go to Admin Settings → Integrations → **+**:

| Field | Value |
|---|---|
| Type | **MCP (Streamable HTTP)**, not OpenAPI |
| URL | `http://host.docker.internal:8000/mcp` |
| Auth | None |

**Attach the tools to the model.** This is the step that's easy to miss. Go to Workspace → Models, edit the model, and under **Tools** tick the Snowstorm server. Then, in the model's **Advanced Params**, set **Function Calling** to **Native**. Without both settings the model answers from memory and never calls a tool.

## 7. Try it

Start a new chat with that model and ask:

- *Is 44054006 a kind of diabetes mellitus?*
- *Find the SNOMED CT concept for "heart attack" and give me its preferred term.*
- *List the direct children of 73211009.*
- *How many concepts does `<<73211009` contain?*

The reply should show which tools it used (`snowstorm_search_concepts`, `snomed_lookup`, `snomed_subsumes`, `snomed_get_children`, `snomed_expand`, ...).

## Choosing a model

Every request sends the definitions of all the MCP tools along with your question. Here that came to **about 13 to 18 thousand input tokens per message** before anyone typed a word. That decides which APIs work:

| Option | Result |
|---|---|
| Free tiers (Gemini, Groq) | Didn't work here. Some models had been retired, there were 503s at busy times, and Groq rejected requests as too large because its free plan allows about 8,000 tokens per minute, less than the tool definitions alone. Usable, at best, for a single question at a quiet hour. |
| Claude API (paid) | Worked first time. At Claude Opus 5.5's $4 per million input tokens, the tool definitions cost about 6 cents per message. Claude Haiku 5.5 or Sonnet 5.5 cost less for experimenting. |
| A local model (Ollama) | Free and private, if the model supports tool calling and your machine can hold its context. Untested here. |

Whatever you use, a free or third-party key may keep or train on what you send. SNOMED code questions are fine. Never put real patient data through it.

## Gotchas

| Symptom | Cause | Fix |
|---|---|---|
| `kubectl` or `helm` errors that look like HTTP responses from Snowstorm, or a refused connection on `localhost:8080` | `KUBECONFIG` isn't set in that terminal, so the client fell back to `http://localhost:8080`, which is the Snowstorm port-forward or nothing | `export KUBECONFIG=...` in every terminal, or add it to your shell profile |
| Open WebUI: "Failed to connect to MCP server" | The port-forward is bound to loopback, it has died (they stop when the pod restarts), or the URL is wrong | Re-run it with `--address 0.0.0.0` and use `http://host.docker.internal:8000/mcp` |
| The model answers but never calls a tool | The tools aren't attached to the model, or function calling isn't Native | Workspace → Models → edit → Tools, and Advanced Params → Function Calling: Native |
| "Request too large" or rate-limit errors on every message | The tool definitions (13 to 18 thousand tokens) exceed a free tier's limits | Use a paid key or a local model |
| A model that worked yesterday now returns "not found" | Free tiers retire models without much notice | Pick a current model ID from the provider's model list |
| Tools are called but find nothing | SNOMED CT isn't loaded yet, or the import failed | Check `curl -s http://localhost:8080/imports/<id>`, then the `$lookup` check in step 3 |
| `GET /mcp` in a browser returns 405 | Expected: the endpoint accepts only POST | Nothing to fix |

## Going further

- **Open WebUI on a VM or in Docker elsewhere.** Publish `/mcp` through the chart (allow-listed to the VM, rate limited), or run the MCP container next to your other MCPs. Both are covered in the chart README, under [Open WebUI outside the cluster](https://github.com/charlmex/helm-charts/tree/main/charts/snowstorm#open-webui-outside-the-cluster).
- **Open WebUI in the same cluster.** No port-forward is needed: use `http://snowstorm-mcp.terminology.svc.cluster.local:8000/mcp` and allow its namespace with `networkPolicy.extraMcpIngressFrom`.
- **Other clients.** Claude Desktop, IDE agents and your own agents connect to the same URL.
