#!/usr/bin/env bash
# Vide un nœud (kubectl drain) pendant que k6 envoie un débit constant, puis le
# remet en service. Échoue si une requête est perdue ou si le drain n'est pas
# terminé avant la fin de la charge : sinon le test ne prouverait rien.
#
#   ./scripts/drain-test.sh platform-worker
#   DURATION=180s ./scripts/drain-test.sh platform-worker2
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
NODE="${1:?usage: drain-test.sh <nœud>}"
# 135 s : cinq pods évincés un par un, avec 10 s de preStop chacun.
export DURATION="${DURATION:-135s}" EXPECT_ZERO=1
K="kubectl --context kind-platform"
stamp() { echo "$(date -u +%H:%M:%S)  $*"; }
placement() {
  $K get pods -A -o custom-columns='POD:.metadata.name,NODE:.spec.nodeName,PHASE:.status.phase' --no-headers \
    | grep -E '^(orders-api|envoy-envoy-gateway-system-platform)-' | sort -k2
}

out=$(mktemp)
log=$(mktemp)
# Quoi qu'il arrive, le nœud revient en service.
trap '$K uncordon "$NODE" >/dev/null 2>&1; rm -f -- "$out" "$log"' EXIT

# Vider un nœud sans proxy ni orders-api réussirait sans rien prouver.
for app in envoy-envoy-gateway-system-platform orders-api; do
  if ! placement | awk -v n="$NODE" '$2 == n' | grep -q "^$app-"; then
    echo "refusé : aucun pod $app sur $NODE, le test ne prouverait rien" >&2
    exit 1
  fi
done
./scripts/load-test.sh --pull || exit 1
echo "Placement avant :"
placement
stamp "k6 démarre ($DURATION)"
./scripts/load-test.sh >"$out" 2>&1 &
k6=$!
sleep 8
stamp "drain de $NODE"
# --disable-eviction n'est pas utilisé : le drain passe par l'API d'éviction,
# donc respecte les PodDisruptionBudget.
$K drain "$NODE" --ignore-daemonsets --delete-emptydir-data --timeout="${DURATION}" >"$log" 2>&1
drain=$?
grep -E '^pod/(orders-api|envoy-envoy|envoy-gateway|kyverno-admission).* evicted|^node/' "$log"
grep -E '^error: unable to drain' "$log" | cut -c1-200
echo "Évictions refusées par un PodDisruptionBudget, puis réessayées :"
grep 'disruption budget' "$log" | sed -E 's/.*pods\/"([^"]*)-[a-z0-9]+-[a-z0-9]+" -n.*/\1/' | sort | uniq -c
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
