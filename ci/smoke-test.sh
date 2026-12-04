#!/usr/bin/env bash
# Deploys the kind overlay and proves the stack works end to end:
# Elasticsearch becomes healthy, Snowstorm starts against it, the REST and
# FHIR APIs answer, and the NetworkPolicy keeps other pods away from
# Elasticsearch.
set -euo pipefail

NS=terminology
dump() {
  echo "::group::Diagnostics"
  kubectl -n "$NS" get all,pvc,networkpolicy -o wide || true
  kubectl -n "$NS" describe pods || true
  kubectl -n "$NS" logs statefulset/elasticsearch --all-containers --tail=200 || true
  kubectl -n "$NS" logs deployment/snowstorm --all-containers --tail=200 || true
  kubectl -n "$NS" get events --sort-by=.lastTimestamp || true
  echo "::endgroup::"
}
trap 'dump' ERR

kubectl apply -k manifests/overlays/kind

kubectl -n "$NS" rollout status statefulset/elasticsearch --timeout=10m
kubectl -n "$NS" rollout status deployment/snowstorm --timeout=10m

kubectl -n "$NS" port-forward svc/snowstorm 8080:8080 >/tmp/port-forward.log 2>&1 &
PF=$!
trap 'kill $PF 2>/dev/null || true' EXIT
for _ in $(seq 1 30); do curl -sf http://localhost:8080/version >/dev/null && break; sleep 2; done

echo "--- /version";        curl -sf http://localhost:8080/version
echo; echo "--- /actuator/health"; curl -sf http://localhost:8080/actuator/health
fail() { echo "FAIL: $*" >&2; dump; exit 1; }

CODESYSTEMS=$(curl -sf http://localhost:8080/codesystems)
grep -q '"shortName" *: *"SNOMEDCT"' <<<"$CODESYSTEMS" || fail "SNOMEDCT code system missing from /codesystems"
echo; echo "--- /codesystems: SNOMEDCT code system present"

METADATA=$(curl -sf -H 'Accept: application/fhir+json' http://localhost:8080/fhir/metadata)
grep -q '"resourceType" *: *"CapabilityStatement"' <<<"$METADATA" || fail "/fhir/metadata did not return a CapabilityStatement"
echo "--- /fhir/metadata: FHIR CapabilityStatement served"

# NetworkPolicy: only pods labelled as Snowstorm may reach Elasticsearch.
# The probe pod satisfies the namespace's restricted Pod Security profile.
es_probe() { # $1 = pod name, $2 = app label
  local overrides='{"spec":{"securityContext":{"runAsNonRoot":true,"runAsUser":10001,"seccompProfile":{"type":"RuntimeDefault"}},"containers":[{"name":"probe","image":"curlimages/curl:8.23.0","command":["curl","-sf","-m","5","http://elasticsearch:9200/_cluster/health"],"securityContext":{"allowPrivilegeEscalation":false,"capabilities":{"drop":["ALL"]}}}]}}'
  kubectl -n "$NS" run "$1" --rm -i --restart=Never --quiet \
    --labels="app.kubernetes.io/name=$2" \
    --image=curlimages/curl:8.23.0 --overrides="$overrides" >/dev/null 2>&1
}
es_probe es-probe-allowed snowstorm || fail "a pod labelled as Snowstorm could not reach Elasticsearch"
echo "--- NetworkPolicy: Snowstorm-labelled pod reaches Elasticsearch"
if es_probe es-probe-denied something-else; then
  fail "a non-Snowstorm pod reached Elasticsearch"
fi
echo "--- NetworkPolicy: other pods are blocked from Elasticsearch"
echo "Smoke test passed"
