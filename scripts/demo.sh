#!/usr/bin/env bash
#
# demo.sh — Provoque un incident sur UN pod d'orders-api et montre ce que
# Kubernetes, Prometheus et l'agent IA en disent.
#
#   ./scripts/demo.sh crash   # exit 1 répété          -> CrashLoopBackOff
#   ./scripts/demo.sh oom     # fuite mémoire (Buffers) -> OOMKilled (137)
#
# Les modes de panne sont des routes d'orders-api (POST /chaos/crash,
# POST /chaos/leak), actives seulement avec CHAOS_ENABLED=true (rollout.yaml).
# Elles ne sont pas exposées par l'ingress pour la démo : le script les
# appelle depuis le pod lui-même (`kubectl exec ... node -e fetch(...)`), ce
# qui vise un pod précis. Les quatre autres continuent de servir.
#
# Variables :
#   CRASH_COUNT     nombre de crashs (défaut 5 : il en faut plus de 3 en
#                   5 min pour OrdersApiCrashLooping)
#   LEAK_MB_PER_S   débit de la fuite (défaut 2 : ~50 s jusqu'à 128Mi, assez
#                   pour voir la mémoire monter dans Prometheus)
#   FORCE=1         lancer même si un canary est en cours (déconseillé : les
#                   redémarrages fausseraient l'analyse)
set -euo pipefail
# shellcheck source=bootstrap/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/../bootstrap/lib.sh"

SCENARIO="${1:-crash}"
APP_NS="orders"
CRASH_COUNT="${CRASH_COUNT:-5}"
LEAK_MB_PER_S="${LEAK_MB_PER_S:-2}"
PROM_URL="http://localhost:30093"

k() { kubectl --context "kind-${CLUSTER_NAME}" "$@"; }

# Appelle une route d'orders-api depuis le conteneur du pod visé. L'image n'a
# ni curl ni wget, mais node a fetch.
chaos() { # chaos <METHOD> <path>
    k -n "$APP_NS" exec "$POD" -c orders-api -- node -e "
        fetch('http://127.0.0.1:3000$2', { method: '$1' })
          .then(async (r) => console.log(r.status, await r.text()))
          .catch((e) => { console.error(e.message); process.exit(1); });"
}

# Redémarrages du conteneur du pod visé.
restarts() {
    k -n "$APP_NS" get pod "$POD" -o jsonpath='{.status.containerStatuses[0].restartCount}'
}

# Mémoire du conteneur vue par Prometheus (cAdvisor), en Mio.
memory_mib() {
    curl -s -m 5 "$PROM_URL/api/v1/query" --data-urlencode \
        "query=max(container_memory_working_set_bytes{namespace=\"$APP_NS\", pod=\"$POD\", container=\"orders-api\"}) / 1048576" \
        | jq -r '.data.result[0].value[1] // "?" | if . == "?" then . else (tonumber | floor | tostring) end'
}

phase=$(k -n "$APP_NS" get rollout orders-api -o jsonpath='{.status.phase}')
if [[ "$phase" != "Healthy" && "${FORCE:-}" != "1" ]]; then
    die "Rollout orders-api en phase '$phase' (canary en cours ?). Attendre Healthy, ou FORCE=1."
fi

# Le premier pod prêt, par ordre de nom : le même pour toute la démo.
POD=$(k -n "$APP_NS" get pods -l app=orders-api --sort-by=.metadata.name \
    -o jsonpath='{range .items[?(@.status.phase=="Running")]}{.metadata.name}{"\n"}{end}' | head -1)
[[ -n "$POD" ]] || die "Aucun pod orders-api Running dans $APP_NS."
log "Pod visé : $APP_NS/$POD (redémarrages : $(restarts))"

case "$SCENARIO" in
    crash)
        log "Scénario : crash ($CRASH_COUNT fois, exit 1)."
        for i in $(seq 1 "$CRASH_COUNT"); do
            # Pendant le back-off du kubelet (10 s, 20 s, 40 s...), le conteneur
            # n'existe pas : on attend qu'il soit de nouveau prêt.
            k -n "$APP_NS" wait --for=condition=Ready "pod/$POD" --timeout=180s >/dev/null \
                || die "Le pod ne redevient pas Ready."
            printf '  [%d/%d] ' "$i" "$CRASH_COUNT"
            chaos POST /chaos/crash || true
            sleep 5
        done
        ;;
    oom)
        before=$(restarts)
        log "Scénario : fuite mémoire à ${LEAK_MB_PER_S} Mio/s jusqu'à l'OOMKill."
        chaos POST "/chaos/leak?mb_per_s=${LEAK_MB_PER_S}"
        for _ in $(seq 1 60); do
            [[ "$(restarts)" != "$before" ]] && break
            log "  mémoire (Prometheus) : $(memory_mib) Mio"
            sleep 5
        done
        ;;
    *)
        die "Scénario inconnu : '$SCENARIO'. Utiliser 'crash' ou 'oom'."
        ;;
esac

echo
log "============================================================"
log " Dernier arrêt du conteneur"
log "============================================================"
k -n "$APP_NS" get pod "$POD" -o jsonpath='{range .status.containerStatuses[0]}restarts={.restartCount} reason={.lastState.terminated.reason} exitCode={.lastState.terminated.exitCode}{"\n"}{end}'
k -n "$APP_NS" describe pod "$POD" | grep -A6 -E '^ +Last State' | head -8 || true

echo
log "============================================================"
log " Événements du pod"
log "============================================================"
k -n "$APP_NS" get events --field-selector "involvedObject.name=$POD" \
    --sort-by=.lastTimestamp 2>/dev/null | tail -8

echo
log "============================================================"
log " Derniers logs avant l'arrêt"
log "============================================================"
k -n "$APP_NS" logs "$POD" -c orders-api --previous --tail=5 2>/dev/null \
    || warn "  (pas de logs du conteneur précédent)"

echo
log "============================================================"
log " Alertes Prometheus"
log "============================================================"
# OrdersApiOOMKilled part au scrape suivant ; OrdersApiCrashLooping demande
# plus de 3 redémarrages en 5 min, puis 1 min de confirmation.
if curl -sf -m 10 "$PROM_URL/-/ready" >/dev/null 2>&1; then
    curl -s -m 10 "$PROM_URL/api/v1/alerts" | jq -r '
        if (.data.alerts | length) == 0 then "  Aucune alerte active pour le moment."
        else .data.alerts[] | "  [\(.state)] \(.labels.alertname)  \(.labels.pod // "")"
        end'
else
    warn "  Prometheus n'est pas joignable sur $PROM_URL."
fi
echo
log "Diagnostic de l'agent, une fois l'alerte livrée : make last-analysis"
