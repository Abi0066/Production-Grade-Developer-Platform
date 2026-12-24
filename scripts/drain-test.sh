#!/usr/bin/env bash
# Vide un nœud (kubectl drain) pendant que k6 envoie un débit constant, puis le
# remet en service. Échoue si une requête est perdue ou si le drain n'est pas
# terminé avant la fin de la charge : sinon le test ne prouverait rien.
#
#   ./scripts/drain-test.sh platform-worker
#   DURATION=120s ./scripts/drain-test.sh platform-worker2
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
NODE="${1:?usage: drain-test.sh <nœud>}"
export DURATION="${DURATION:-90s}" EXPECT_ZERO=1
K="kubectl --context kind-platform"
stamp() { echo "$(date -u +%H:%M:%S)  $*"; }
placement() {
  $K get pods -A -o custom-columns='POD:.metadata.name,NODE:.spec.nodeName,PHASE:.status.phase' --no-headers \
    | grep -E '^(orders-api|envoy-envoy-gateway-system-platform)-' | sort -k2
}

out=$(mktemp)
# Quoi qu'il arrive, le nœud revient en service.
trap '$K uncordon "$NODE" >/dev/null 2>&1; rm -f -- "$out"' EXIT

echo "Placement avant :"
placement
stamp "k6 démarre ($DURATION)"
./scripts/load-test.sh >"$out" 2>&1 &
k6=$!
sleep 8
stamp "drain de $NODE"
# --disable-eviction n'est pas utilisé : le drain passe par l'API d'éviction,
# donc respecte les PodDisruptionBudget.
$K drain "$NODE" --ignore-daemonsets --delete-emptydir-data --timeout="${DURATION}" 2>&1 \
  | grep -E 'orders-api|envoy-envoy|error|drained|Cannot evict' | cut -c1-200 | uniq -c
drain=${PIPESTATUS[0]}
during=0
if kill -0 "$k6" 2>/dev/null; then during=1; fi
stamp "drain terminé (code $drain), k6 encore actif : $([ $during = 1 ] && echo oui || echo non)"
echo "Placement après le drain :"
placement
wait "$k6"
load=$?
stamp "k6 terminé (code $load)"
if grep -q 'msg="KO ' "$out"; then
  echo "Requêtes en échec, par seconde de départ (30 premières lignes) :"
  grep -oE 'KO [^"]*' "$out" | sed -E 's/^KO [0-9-]+T([0-9:]{8})[^ ]* /\1  /' | sort | uniq -c | head -30
fi
grep -vE 'msg="KO |thresholds on metrics' "$out"
$K uncordon "$NODE"
if [ "$drain" -ne 0 ] || [ "$during" -ne 1 ] || [ "$load" -ne 0 ]; then
  echo "RÉSULTAT : ÉCHEC (drain=$drain, k6 actif pendant tout le drain=$during, k6=$load)"
  exit 1
fi
echo "RÉSULTAT : zéro requête perdue pendant le drain de $NODE"
