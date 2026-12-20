# Snowstorm Terminology Server on Kubernetes

[![validate](https://github.com/charlmex/Snowstorm-Terminology-Server/actions/workflows/validate.yaml/badge.svg)](https://github.com/charlmex/Snowstorm-Terminology-Server/actions/workflows/validate.yaml)

**A clinical terminology service (SNOMED CT, FHIR R4) run as a hardened, GitOps-managed platform service behind Keycloak login, with every change deployed to a test cluster in CI.**

GitOps deployment of [Snowstorm](https://github.com/IHTSDO/snowstorm), SNOMED International's open-source SNOMED CT terminology server, on Kubernetes. Argo CD syncs it from this repository, Elasticsearch runs as its own StatefulSet, and Traefik puts Keycloak login in front of it.

## At a glance

- **What it demonstrates:** running a stateful, JVM-heavy healthcare service properly on Kubernetes. Elasticsearch moved out of a sidecar into its own StatefulSet, probes and memory sized for the JVM, the `restricted` Pod Security Standard, NetworkPolicies tested both ways in CI, and SSO at the edge for an app with no login of its own.
- **Run it locally:** see [Quickstart](#quickstart).
- **How it fits:** the building blocks it assumes (ArgoCD, Keycloak, Traefik) are built out as a full platform in [k8s-platform-bootstrap](https://github.com/charlmex/k8s-platform-bootstrap) and explained in the [platform engineering handbook](https://github.com/charlmex/platform-engineering-handbook).

## Quickstart

Needs Docker, [kind](https://kind.sigs.k8s.io/), kubectl and about 4 GB of free memory. This deploys the same `kind` overlay CI uses and runs its smoke test:

```bash
kind create cluster --config ci/kind-config.yaml
ci/smoke-test.sh        # deploys manifests/overlays/kind, waits, checks REST, FHIR and the NetworkPolicy
kubectl -n terminology port-forward svc/snowstorm 8080:8080
# open http://localhost:8080 for the Swagger UI (no concepts until you load SNOMED CT)
```

Tear down with `kind delete cluster`.

## Why a health platform needs a terminology server

Clinical systems don't store "heart attack" as free text. They store a code, such as SNOMED CT concept `22298006 |Myocardial infarction|`, so that a GP system, a hospital EHR, a lab and an analytics pipeline all mean the same thing. SNOMED CT has more than 350,000 active concepts linked in a polyhierarchy (myocardial infarction *is a* ischaemic heart disease *is a* heart disease ...). Using it well takes more than a lookup table:

- **Validation.** Is this code real, active, and allowed in this field? A FHIR `Condition.code` bound to a value set needs checking at write time (`$validate-code`).
- **Search and data entry.** Clinicians type "MI" and expect a ranked pick list of concepts with their synonyms (`$expand` with a filter).
- **Subsumption and analytics.** "All patients with any kind of diabetes" means every descendant of `73211009 |Diabetes mellitus|`, which you get from an [ECL](https://docs.snomed.org/snomed-ct-specifications/snomed-ct-expression-constraint-language) query such as `<< 73211009`, not a hand-maintained code list.
- **Versioning.** SNOMED International publishes a new International Edition every month, and national extensions (UK, US, Australia, and others) follow their own cycles. Records coded against last year's release still have to resolve, and inactivated concepts need their replacements.

Snowstorm does all of this behind two APIs: its native REST API (used by the SNOMED CT browser and authoring tools) and a **FHIR R4 terminology service** (`/fhir`: `CodeSystem/$lookup`, `$validate-code`, `$subsumes`, `ValueSet/$expand`, `ConceptMap/$translate`). Running it as a shared platform service means every FHIR server, EHR integration and data pipeline asks one place, against one controlled set of releases, instead of each embedding its own copy of the terminology.

> **Licensing:** SNOMED CT content is licensed. Use is free in SNOMED International member countries through the national release centre, and otherwise needs an affiliate licence ([MLDS](https://mlds.ihtsdotools.org/)). This repository contains no SNOMED CT content: the release files are loaded at runtime (see [Loading SNOMED CT](#loading-snomed-ct)).

## Architecture

```mermaid
flowchart LR
  user([Clinician / app]) -->|HTTPS| traefik[Traefik<br/>websecure]
  traefik -->|ForwardAuth| tfa[traefik-forward-auth]
  tfa <-->|OIDC| kc[(Keycloak)]
  traefik -->|authenticated| snow[Snowstorm<br/>Deployment]
  snow -->|:9200, NetworkPolicy| es[(Elasticsearch<br/>StatefulSet + PVC)]
  argocd[Argo CD] -. syncs manifests/overlays/production .-> snow & es
```

| Component | Version | Kind | Why |
|---|---|---|---|
| Snowstorm | `11.0.0` | Deployment, 1 replica, `Recreate` | Stateless API; one writer at a time against the index |
| Elasticsearch | `8.19.8` | StatefulSet, 1 replica, 50 Gi PVC | Snowstorm's only datastore. 8.19.8 is the version SNOMED International pairs with Snowstorm 11 (10.1+ needs 8.11.1 or later) |

## Repository layout

```
argocd/snowstorm-application.yaml   Argo CD Application (points at manifests/overlays/production)
manifests/
  base/                             Elasticsearch, Snowstorm, Services, Elasticsearch NetworkPolicy
  overlays/production/              Namespace (restricted Pod Security), Traefik Middleware, Ingress, NetworkPolicy
  overlays/kind/                    Scaled-down copy CI deploys to a kind cluster
ci/                                 kind config and the smoke test
docs/llm-local-lab.md               Guide: query SNOMED CT from an LLM chat (Open WebUI + MCP)
mcp/                                Pinned build of SNOMED International's MCP server for LLM clients
.github/workflows/validate.yaml     kubeconform, kube-linter, kind deploy
.github/workflows/mcp-image.yaml    Builds, smoke-tests and publishes the MCP server image
.kube-linter.yaml                   kube-linter config; every exclusion has a reason
```

## Design decisions

**Elasticsearch has its own StatefulSet.** The original version ran Elasticsearch as a second container in the Snowstorm pod with a `hostPath` volume. That ties the index to one node's disk, restarts the database whenever the API restarts, and gives both containers one shared fate for probes and scheduling. As a StatefulSet with a `volumeClaimTemplate`, Elasticsearch keeps a stable identity and a real PersistentVolume, and Snowstorm can be upgraded or rolled back without touching the index.

**Single-node discovery.** Elasticsearch 8 waits for master-eligible peers unless told otherwise, so without `discovery.type=single-node` the pod never becomes ready. Single-node mode also means the `vm.max_map_count` bootstrap check is only a warning, so the pod needs no privileged sysctl init container. For large indexes, set `vm.max_map_count=262144` on the nodes through the node image or a tuning DaemonSet.

**Memory sized to the JVM.** Elasticsearch gets a 2 GiB heap inside a 4 GiB limit: Lucene relies on the OS page cache for the rest, and that cache is what makes ECL queries fast. Snowstorm sizes its heap from its own 4 GiB limit (`MaxRAMPercentage=75`), so the limit is the only setting to change. Requests equal limits for memory, which avoids OOM kills under node pressure. CPU has requests but no limit, to avoid CFS throttling stalling the JVMs.

**Probes check the pod itself.** The kubelet calls the container directly. The old liveness probe curled the *Service*, so a healthy pod could be killed because a different endpoint was down. Now:

| | Startup | Readiness | Liveness |
|---|---|---|---|
| Elasticsearch | `/_cluster/health?local=true` (up to 5 min) | `wait_for_status=yellow` | TCP on transport port |
| Snowstorm | `/version` (up to 5 min) | `/actuator/health` | `/version` |

Snowstorm also has an init container that waits for Elasticsearch to report yellow, so a cold start shows a clear `Init` state instead of a crash loop.

**Hardened runtime.** Both workloads run as non-root, with all capabilities dropped, no privilege escalation, `RuntimeDefault` seccomp and no service account token, so the namespace enforces the `restricted` Pod Security Standard. Snowstorm also has a read-only root filesystem. Two details came from testing the real image:

- The 11.0.0 image is built with Jib and runs on Java 25. It fails at startup with `InaccessibleObjectException ... does not "opens java.util"` unless the JVM gets `--add-opens=java.base/java.util=ALL-UNNAMED`. That flag goes in `JDK_JAVA_OPTIONS`, because the image starts `java` directly and ignores `ES_JAVA_OPTS`.
- Snowstorm writes `authoring-traceability.log` to its working directory. With a read-only root, the working directory is moved to a writable `emptyDir`.

**Elasticsearch security posture.** X-Pack security is off and the network is the boundary. A NetworkPolicy lets only Snowstorm pods reach port 9200 and blocks the transport port entirely, and a second policy lets only Traefik reach Snowstorm, so the Keycloak check on the Ingress can't be bypassed from inside the cluster. CI tests the Elasticsearch policy both ways. If the cluster network is shared with less trusted workloads, the next step is to turn on X-Pack security, keep the password in a Secret delivered by External Secrets or Sealed Secrets, and pass `--elasticsearch.username` and `--elasticsearch.password` to Snowstorm.

## Authentication with Keycloak

Snowstorm has no login of its own, so authentication happens at the edge:

1. A request for `https://snowstorm.example.com` reaches Traefik on the `websecure` entrypoint.
2. The Ingress annotation `terminology-keycloak-forward-auth@kubernetescrd` attaches the [ForwardAuth middleware](manifests/overlays/production/middleware.yaml). Kubernetes CRD middlewares are named `<namespace>-<name>@kubernetescrd`.
3. Traefik sends the request headers to [traefik-forward-auth](https://github.com/thomseddon/traefik-forward-auth). If there's no valid session cookie, it answers with a redirect to Keycloak's login page (OIDC authorization-code flow).
4. After login, Keycloak redirects back to traefik-forward-auth's `/_oauth` callback, which sets a signed session cookie.
5. The next ForwardAuth check returns `200`, and Traefik forwards the request to Snowstorm with `X-Forwarded-User` set to the user's identity.

traefik-forward-auth needs a confidential Keycloak client (with redirect URI `https://snowstorm.example.com/_oauth`) and roughly this configuration:

```
DEFAULT_PROVIDER=oidc
PROVIDERS_OIDC_ISSUER_URL=https://keycloak.example.com/realms/<realm>
PROVIDERS_OIDC_CLIENT_ID=snowstorm
PROVIDERS_OIDC_CLIENT_SECRET=<from a Secret>
SECRET=<random cookie-signing key, from a Secret>
```

The flow suits people using the browser and Swagger UI. FHIR servers and integration engines can't follow a login redirect, so the next step for system-to-system traffic is a second route that validates a Keycloak-issued bearer token (client credentials grant), for example oauth2-proxy with `--skip-jwt-bearer-tokens`, or Traefik's JWT plugin.

## Deploying

Prerequisites: Argo CD, Traefik (v2.10+ or v3, `traefik.io` CRDs) in the `traefik` namespace, traefik-forward-auth in the `auth` namespace, Keycloak, a default StorageClass, and a TLS secret `snowstorm-tls` (for example from cert-manager).

```bash
# Change snowstorm.example.com in manifests/overlays/production/ingress.yaml first
kubectl apply -f argocd/snowstorm-application.yaml
```

Argo CD creates the `terminology` namespace from the overlay and keeps everything in sync. It prunes removed resources but never the Elasticsearch volume, because PVCs from a StatefulSet's `volumeClaimTemplates` aren't deleted with it.

## Loading SNOMED CT

A fresh Snowstorm has an empty `SNOMEDCT` code system on branch `MAIN`. Content comes from an RF2 release archive (for example `SnomedCT_InternationalRF2_PRODUCTION_<date>T120000Z.zip`) downloaded from MLDS or your national release centre.

Imports are admin work, so they go through a port-forward rather than the public Ingress:

```bash
kubectl -n terminology port-forward svc/snowstorm 8080:8080

# 1. Create an import job. Snapshot for the first load; the Location header holds the job id.
curl -si -X POST http://localhost:8080/imports \
  -H 'Content-Type: application/json' \
  -d '{"branchPath": "MAIN", "type": "SNAPSHOT", "createCodeSystemVersion": true}' | grep -i location

# 2. Upload the release archive to that job.
curl -X POST http://localhost:8080/imports/<id>/archive \
  -F file=@SnomedCT_InternationalRF2_PRODUCTION_20261101T120000Z.zip

# 3. Poll until status is COMPLETED (the International Edition takes the better part of an hour).
curl -s http://localhost:8080/imports/<id>
```

The archive is unpacked into `/tmp`, which is an 8 GiB `emptyDir`. With `createCodeSystemVersion: true`, each release becomes a version (`MAIN/2026-11-01`) that clients can pin with FHIR's `system-version` parameter.

For later releases, import the release's `DELTA` on top of `MAIN` the same way. Take an Elasticsearch snapshot before each import, so a failed or wrong import can be rolled back without starting over.

Quick checks once loaded:

```bash
curl -s 'http://localhost:8080/fhir/CodeSystem/$lookup?system=http://snomed.info/sct&code=22298006'
curl -s 'http://localhost:8080/MAIN/concepts?ecl=%3C%3C73211009&limit=5'
```

## Continuous integration

[`validate.yaml`](.github/workflows/validate.yaml) runs on every push and pull request:

1. **Render** both overlays with `kubectl kustomize`.
2. **kubeconform** in strict mode against Kubernetes 1.34 schemas, plus the [CRDs-catalog](https://github.com/datreeio/CRDs-catalog) for the Traefik `Middleware` and the Argo CD `Application`.
3. **kube-linter** with every built-in check enabled. The few exclusions in [`.kube-linter.yaml`](.kube-linter.yaml) each have a written reason.
4. **kind deploy.** Creates a kind cluster, applies the `kind` overlay (same images, probes and security settings, smaller heaps), waits for both rollouts, then [`ci/smoke-test.sh`](ci/smoke-test.sh) checks `/version`, `/actuator/health`, the `SNOMEDCT` code system and the FHIR `CapabilityStatement`. It also proves the NetworkPolicy: a Snowstorm-labelled pod can reach Elasticsearch and any other pod can't.

## Scaling and next steps

- **Read replicas.** Snowstorm can run extra read-only replicas (`--snowstorm.rest-api.readonly=true`) behind the same Elasticsearch for high query volume, with a single writer for imports.
- **Elasticsearch HA.** Three master-eligible data nodes (or the ECK operator) with snapshots to object storage, once the terminology service is on a critical path.
- **Machine-to-machine auth.** A bearer-token route for FHIR clients, as described above.
- **LLM access over MCP.** The [snowstorm Helm chart](https://github.com/charlmex/helm-charts/tree/main/charts/snowstorm#mcp-server-for-llms) can run SNOMED International's MCP server next to Snowstorm (`mcp.enabled: true`), so agents look up and validate codes against the terminology server instead of guessing them. [`mcp/`](mcp/) explains why it reuses upstream and builds the image. To try it end to end, [Ask an LLM about SNOMED CT](docs/llm-local-lab.md) walks through a local lab: kind, Snowstorm with SNOMED CT loaded, the MCP server and Open WebUI.
- **Observability.** Scrape Snowstorm's Spring Boot Actuator metrics and Elasticsearch's exporter into Prometheus, and alert on import failures and heap pressure.
