#!/usr/bin/env bash
# Captures docs/evidence/06a-telemetry-pipeline.txt (body only, the header is
# written by hand): traces from Envoy into orders-api in Tempo, pod logs in
# Loki, both linked in Grafana.
#
#   ./scripts/evidence-06a.sh > /tmp/06a.txt
#
# Needs the cluster from `make up` and the Grafana NodePort (30094). The
# Grafana password is read from its Secret and never printed. Section 6
# deletes one orders-api pod (the Rollout recreates it); section 7 starts
# and deletes a throwaway busybox pod in `default`.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
K="kubectl --context kind-platform"
P=$($K -n aiops get secret aiops-grafana-admin -o jsonpath='{.data.password}' | base64 -d)
G="http://localhost:30094"
# Password passed to curl on stdin (-K -), never on its command line (ps).
gq() { printf 'user = "admin:%s"\n' "$P" | curl -s -K - "$@"; }
sec() { echo; echo "## $*"; }
run() { echo "\$ $1"; eval "$1" 2>&1; echo; }  # one string: the command shown is the one run

read -r -d '' SPANS_PY <<'EOF'
import json, sys
d = json.load(sys.stdin)
for b in d.get("batches", d.get("resourceSpans", [])):
    attrs = {a["key"]: list(a["value"].values())[0] for a in b["resource"]["attributes"]}
    for ss in b.get("scopeSpans", b.get("instrumentationLibrarySpans", [])):
        for s in ss["spans"]:
            print(f'{attrs.get("service.name", "-"):15} version={attrs.get("service.version", "-"):3} '
                  f'pod={attrs.get("k8s.pod.name", "-"):32} span={s["name"]}')
EOF
read -r -d '' DS_PY <<'EOF'
import json, sys
d = json.load(sys.stdin)
print(d.get("name"), d.get("url"))
print(json.dumps(d.get("jsonData"), indent=1, ensure_ascii=False))
EOF
read -r -d '' LATEST_PY <<'EOF'
import json, sys
t = json.load(sys.stdin)["traces"]
print(max(t, key=lambda x: int(x["startTimeUnixNano"]))["traceID"].rjust(32, "0"))
EOF
read -r -d '' LINES_PY <<'EOF'
import json, sys
r = json.load(sys.stdin)["data"]["result"]
for s in r:
    for v in s["values"]:
        print(s["stream"].get("k8s_pod_name", "-"), s["stream"].get("k8s_container_name", "-"), "|", v[1][:300])
print(sum(len(s["values"]) for s in r), "ligne(s)")
EOF

sec "1. Plateforme"
run "git log --oneline -1"
run "$K -n argocd get applications.argoproj.io"
run "$K -n aiops get pods -l 'app in (loki,tempo,otel-gateway,grafana)' -o wide | cut -c1-110"
run "$K -n otel-agent get pods -o wide | cut -c1-110"
run "$K get ns otel-agent -L pod-security.kubernetes.io/enforce,pod-security.kubernetes.io/audit"
echo "\$ versions : Loki et Tempo (buildinfo, via Grafana), image du collecteur"
gq "$G/api/datasources/proxy/uid/loki/loki/api/v1/status/buildinfo"; echo
gq "$G/api/datasources/proxy/uid/tempo/api/status/buildinfo"; echo
run "$K -n aiops get deploy otel-gateway -o jsonpath='{.spec.template.spec.containers[0].image}{\"\\n\"}'"

sec "2. orders-api instrumenté sans changer son image"
POD=$($K -n orders get pods -l app=orders-api -o jsonpath='{.items[0].metadata.name}')
run "$K -n orders get pod $POD -o jsonpath='{.spec.initContainers[0].image}{\"\\n\"}{.spec.containers[0].image}{\"\\n\"}'"
run "$K -n orders exec $POD -c orders-api -- du -sh /otel-auto-instrumentation-nodejs"
run "$K -n orders get pod $POD -o jsonpath='{range .spec.containers[0].env[*]}{.name}={.value}{\"\\n\"}{end}' | grep -E '^(NODE_OPTIONS|OTEL_)'"

sec "3. Une trace traverse Envoy puis orders-api (Tempo)"
echo "pods orders-api actuels :"
$K -n orders get pods -l app=orders-api -o name
NOW=$(date +%s)
TID=$(gq -G "$G/api/datasources/proxy/uid/tempo/api/search" \
  --data-urlencode 'q={ resource.service.name = "orders-api" && span.http.route = "/api/orders" }' \
  --data-urlencode "start=$((NOW - 300))" --data-urlencode "end=$NOW" --data-urlencode 'limit=20' \
  | python3 -c "$LATEST_PY")
echo "trace la plus récente des 5 dernières minutes : $TID"
echo
echo "\$ curl Grafana -> Tempo /api/traces/$TID (services et spans)"
gq "$G/api/datasources/proxy/uid/tempo/api/traces/$TID" | python3 -c "$SPANS_PY"
echo

sec "4. Le log d'accès de cette requête, retrouvé dans Loki par son trace_id"
echo "\$ LogQL {k8s_namespace_name=~\"envoy-gateway-system|orders\"} |= \"$TID\" (requête du bouton « Logs for this span » de Grafana)"
gq -G "$G/api/datasources/proxy/uid/loki/loki/api/v1/query_range" \
  --data-urlencode "query={k8s_namespace_name=~\"envoy-gateway-system|orders\"} |= \"$TID\"" \
  --data-urlencode 'limit=5' | python3 -c "$LINES_PY"
echo

sec "5. Sources de données Grafana : Loki -> Tempo (derivedFields), Tempo -> Loki (tracesToLogsV2)"
for ds in loki tempo; do
  echo "\$ GET /api/datasources/uid/$ds"
  gq "$G/api/datasources/uid/$ds" | python3 -c "$DS_PY"
  echo
done

sec "6. Les logs survivent à la suppression du pod"
VICTIM=$($K -n orders get pods -l app=orders-api -o jsonpath='{.items[-1].metadata.name}')
echo "pod supprimé : $VICTIM"
run "$K -n orders delete pod $VICTIM --wait=true"
run "$K -n orders logs $VICTIM 2>&1 | head -1"
echo "\$ LogQL {k8s_namespace_name=\"orders\", k8s_pod_name=\"$VICTIM\"} (après suppression)"
gq -G "$G/api/datasources/proxy/uid/loki/loki/api/v1/query_range" \
  --data-urlencode "query={k8s_namespace_name=\"orders\", k8s_pod_name=\"$VICTIM\"}" \
  --data-urlencode 'limit=10' --data-urlencode 'direction=forward' | python3 -c "$LINES_PY"
echo

sec "7. Flux interdits : un pod de default ne joint ni Loki, ni Tempo, ni otel-gateway"
$K -n default run np-probe --image=docker.io/library/busybox:1.36 --restart=Never --command -- sleep 300 >/dev/null
$K -n default wait --for=condition=Ready pod/np-probe --timeout=90s >/dev/null
for url in http://loki.aiops.svc.cluster.local:3100/ready http://tempo.aiops.svc.cluster.local:3200/ready http://otel-gateway.aiops.svc.cluster.local:4318/; do
  run "$K -n default exec np-probe -- wget -q -T 5 -O /dev/null $url && echo JOINT || echo BLOQUÉ"
done
$K -n default delete pod np-probe --wait=false >/dev/null

sec "8. Mémoire"
run "$K top pods -n aiops --no-headers 2>/dev/null | grep -E 'loki|tempo|otel' || echo 'metrics-server absent : pas de kubectl top'"
run "free -m | sed -n 1,2p"
