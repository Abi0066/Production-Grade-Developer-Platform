#!/usr/bin/env bash
# Captures the body of docs/evidence/06b-agent-cites-loki.txt and
# 06c-analysis-quotes-loki.txt: a v3 release that
# fails every /api/orders request is aborted by the canary analysis, the alert
# reaches the agent, and the agent's analysis cites the Envoy access log of a
# failing v3 request, found in Loki through the error trace in Tempo.
#
#   ./scripts/evidence-06b.sh > /tmp/06b.txt
#
# It releases through Git like scripts/canary-demo-gitops.sh: two commits on
# the current branch (v3 with FAIL_RATE=100, then back to v2), pushed. Run it
# on a working branch that Argo CD follows, never on main. The Grafana password
# is read from its Secret and never printed.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
if [ "$(git branch --show-current)" = main ]; then
  echo "refused: this script pushes releases, run it on a working branch" >&2
  exit 1
fi
export PATH="$HOME/.local/bin:$PATH"
K="kubectl --context kind-platform"
PROM=http://localhost:30093
P=$($K -n aiops get secret aiops-grafana-admin -o jsonpath='{.data.password}' | base64 -d)
G="http://localhost:30094"
# Password passed to curl on stdin (-K -), never on its command line (ps).
gq() { printf 'user = "admin:%s"\n' "$P" | curl -s -K - "$@"; }
sec() { echo; echo "## $*"; }
run() { echo "\$ $1"; eval "$1" 2>&1; echo; }
stamp() { echo "$(date -u +%H:%M:%S)  $*"; }
wait_for() { # wait_for <seconds> <description> <command...>
  local secs="$1" what="$2"
  shift 2
  local deadline=$((SECONDS + secs))
  until "$@" >/dev/null 2>&1; do
    if [ $SECONDS -ge $deadline ]; then stamp "TIMEOUT : $what"; return 1; fi
    sleep 5
  done
  stamp "$what"
}
rollout_phase() { [ "$($K -n orders get rollout orders-api -o jsonpath='{.status.phase}')" = "$1" ]; }
alert_firing() {
  curl -s -m 5 "$PROM/api/v1/alerts" \
    | jq -e '[.data.alerts[] | select(.labels.alertname=="OrdersApiRolloutAborted" and .state=="firing")] | length > 0'
}
alert_gone() { ! alert_firing; }
# The agent's analysis of THIS release: matched on the commit it reports, so
# a result left by an earlier run is never taken for this one.
agent_result() {
  $K -n aiops logs deploy/aiops-agent --since=15m | grep ANALYSIS_RESULT \
    | sed 's/^.*ANALYSIS_RESULT //' \
    | jq -c --arg rel "$REL" 'select(.alertname=="OrdersApiRolloutAborted" and ((.canary.revision // "") | startswith($rel)))' \
    | tail -1
}
agent_line() { [ -n "$(agent_result)" ]; }

read -r -d '' SPANS_PY <<'EOF'
import json, sys
d = json.load(sys.stdin)
for b in d.get("batches", d.get("resourceSpans", [])):
    attrs = {a["key"]: list(a["value"].values())[0] for a in b["resource"]["attributes"]}
    for ss in b.get("scopeSpans", b.get("instrumentationLibrarySpans", [])):
        for s in ss["spans"]:
            status = (s.get("status") or {}).get("code", "")
            http = {a["key"]: list(a["value"].values())[0] for a in s.get("attributes", [])}
            code = http.get("http.response.status_code", http.get("http.status_code", ""))
            print(f'{attrs.get("service.name", "-"):15} version={attrs.get("service.version", "-"):3} '
                  f'pod={attrs.get("k8s.pod.name", "-"):32} span={s["name"]} http={code} status={status}')
EOF
read -r -d '' LINES_PY <<'EOF'
import json, sys
r = json.load(sys.stdin)["data"]["result"]
for s in r:
    for v in s["values"]:
        print(s["stream"].get("k8s_pod_name", "-"), "|", v[1][:300])
print(sum(len(s["values"]) for s in r), "ligne(s)")
EOF

sec "1. Plateforme et image de l'agent"
run "git log --oneline -1"
run "$K -n argocd get applications.argoproj.io"
run "$K -n aiops get deploy aiops-agent -o jsonpath='{.spec.template.spec.containers[0].image}{\"\\n\"}'"
run "$K -n aiops get pods -l app=aiops-agent -o jsonpath='{range .items[*]}{.metadata.name} ready={.status.containerStatuses[0].ready} imageID={.status.containerStatuses[0].imageID}{\"\\n\"}{end}'"
echo "L'agent joint Loki et Tempo (URL par défaut de agent/app/main.py, NetworkPolicy loki-ingress et tempo-ingress) :"
for url in http://loki.aiops.svc.cluster.local:3100/ready http://tempo.aiops.svc.cluster.local:3200/ready; do
  run "$K -n aiops exec deploy/aiops-agent -- python -c \"import urllib.request; print('$url', urllib.request.urlopen('$url', timeout=5).status)\""
done

sec "2. Release v3 avec FAIL_RATE=100, poussée dans Git"
run "./scripts/bump-and-push.sh v3 100"
REL=$(git rev-parse --short HEAD)
wait_for 600 "Rollout abandonné (phase Degraded)" rollout_phase Degraded
run "$K -n orders get rollout orders-api -o jsonpath='{.status.message}{\"\\n\"}'"

sec "3. Alerte OrdersApiRolloutAborted (Prometheus -> Alertmanager -> agent)"
wait_for 300 "alerte OrdersApiRolloutAborted en état firing" alert_firing
run "curl -s -m 5 '$PROM/api/v1/alerts' | jq -r '.data.alerts[] | select(.labels.alertname==\"OrdersApiRolloutAborted\") | \"[\\(.state)] \\(.labels.alertname) rollout=\\(.labels.rollout) namespace=\\(.labels.namespace)\"'"

sec "4. Analyse de l'agent : verdict du code, citation de Loki"
wait_for 300 "ligne ANALYSIS_RESULT de l'agent pour cette alerte" agent_line
run "./scripts/last-analysis.sh 15m | sed -e 's/\\x1b\\[[0-9;]*m//g'"
RESULT=$(agent_result)
TID=$(echo "$RESULT" | jq -r '.loki_citation.trace_id // empty')
echo "Contrôles sur la ligne ANALYSIS_RESULT (commit de la release : $REL) :"
echo "$RESULT" | jq -r '"  verdict=\(.verdict.code)  version canary=\(.canary.canary_version)  citation.source=\(.loki_citation.source)  citation.trace_id=\(.loki_citation.trace_id)  traces en erreur=\(.error_traces | length)  citation_in_analysis=\(.citation_in_analysis)"'
# The published text must hold the Loki line, quoted by the LLM
# (citation_in_analysis=true) or appended by the code (attach_citation).
echo "$RESULT" | jq -r '"  ligne de loki_citation présente dans le texte de l analyse : \(if .loki_citation then (.loki_citation.line | rtrimstr(" [...]")) as $l | ($l != "" and (.analysis | contains($l))) else "pas de citation" end)"'
echo
echo "Fin du texte de l'analyse (champ analysis de ANALYSIS_RESULT) :"
echo "$RESULT" | jq -r '.analysis' | tail -4
echo

sec "5. La trace citée : une requête v3 en erreur (Tempo)"
if [ -n "$TID" ]; then
  echo "\$ curl Grafana -> Tempo /api/traces/$TID"
  gq "$G/api/datasources/proxy/uid/tempo/api/traces/$TID" | python3 -c "$SPANS_PY"
  echo
  sec "6. Ses logs (Loki), retrouvés par le trace_id"
  echo "\$ LogQL {k8s_namespace_name=~\"envoy-gateway-system|orders\"} |= \"$TID\""
  gq -G "$G/api/datasources/proxy/uid/loki/loki/api/v1/query_range" \
    --data-urlencode "query={k8s_namespace_name=~\"envoy-gateway-system|orders\"} |= \"$TID\"" \
    --data-urlencode 'limit=5' | python3 -c "$LINES_PY"
  echo
  echo "Lien Grafana enregistré par l'agent :"
  echo "$RESULT" | jq -r '.error_traces[0].grafana_url'
else
  echo "pas de trace_id dans la citation"
fi

sec "7. Retour à v2 dans Git, l'alerte retombe"
run "./scripts/bump-and-push.sh v2 0"
wait_for 600 "Rollout Healthy" rollout_phase Healthy
wait_for 600 "alerte OrdersApiRolloutAborted retombée" alert_gone
run "$K -n argocd get application orders-api -o jsonpath='sync={.status.sync.status} health={.status.health.status}{\"\\n\"}'"
run "git log --oneline -3"
