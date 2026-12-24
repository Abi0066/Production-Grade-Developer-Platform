#!/usr/bin/env bash
# Publie une version d'orders-api par Git pendant que k6 envoie un débit
# constant, jusqu'à la disparition des anciens pods.
#
#   ./scripts/upgrade-test.sh v2 0      # version saine : zéro requête perdue
#   ./scripts/upgrade-test.sh v3 100    # version cassée : mesure la part
#                                       # d'erreurs que le canary laisse passer
#
# Comme scripts/bump-and-push.sh, il committe et pousse sur la branche
# courante : à lancer sur une branche de travail suivie par Argo CD.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
VERSION="${1:?usage: upgrade-test.sh <version> [taux_echec]}"
FAIL_RATE="${2:-0}"
if [ "$(git branch --show-current)" = main ]; then
  echo "refusé : ce script publie des versions, le lancer sur une branche de travail" >&2
  exit 1
fi
if [ "$FAIL_RATE" = 0 ]; then EXPECT_ZERO=1 WANT=Healthy; else EXPECT_ZERO=0 WANT=Degraded; fi
# Canary : deux pauses de 90 s, puis 30 s avant l'arrêt des anciens pods.
export EXPECT_ZERO DURATION="${DURATION:-330s}"
K="kubectl --context kind-platform --request-timeout=8s"
stamp() { echo "$(date -u +%H:%M:%S)  $*"; }
state() {
  $K -n orders get rollout orders-api \
    -o jsonpath='{.status.phase} poids={.status.canary.weights.canary.weight}'
}
# Un seul ReplicaSet sert, et aucun pod n'est en cours d'arrêt.
settled() {
  [ "$($K -n orders get pods -l app=orders-api -o json \
    | jq -r '[.items[] | .metadata.labels["rollouts-pod-template-hash"]] | "\(length) \(unique | length)"')" = "5 1" ]
}

# Sans nouvelle version à déployer, le test réussirait sans rien prouver.
MANIFEST=gitops/apps/orders-api/rollout.yaml
if python3 scripts/render-version.py "$VERSION" "$FAIL_RATE" "$MANIFEST" | cmp -s - "$MANIFEST"; then
  echo "refusé : $VERSION (échec $FAIL_RATE %) est déjà la version dans Git" >&2
  exit 1
fi
if [ "$($K -n orders get rollout orders-api -o jsonpath='{.status.phase}')" != Healthy ]; then
  echo "refusé : le Rollout n'est pas Healthy au départ" >&2
  exit 1
fi
pod_hash() { $K -n orders get rollout orders-api -o jsonpath='{.status.currentPodHash}'; }
before=$(pod_hash)
./scripts/load-test.sh --pull || exit 1

out=$(mktemp)
trap 'rm -f -- "$out"' EXIT
stamp "k6 démarre ($DURATION)"
./scripts/load-test.sh >"$out" 2>&1 &
k6=$!
sleep 5
./scripts/bump-and-push.sh "$VERSION" "$FAIL_RATE" 2>&1 | grep -E '^(pushed|synced)'
bump=${PIPESTATUS[0]}
prev=""
done_in_time=0
while [ "$bump" -eq 0 ] && kill -0 "$k6" 2>/dev/null; do
  cur=$(state)
  if [ "$cur" != "$prev" ]; then stamp "rollout : $cur"; prev=$cur; fi
  if [ "${cur%% *}" = "$WANT" ] && [ "$(pod_hash)" != "$before" ] && settled; then
    stamp "terminé ($WANT, anciens pods arrêtés), k6 encore actif"
    done_in_time=1
    break
  fi
  sleep 2
done
wait "$k6"
load=$?
stamp "k6 terminé (code $load)"
if grep -q 'msg="KO ' "$out"; then
  echo "Requêtes en échec, par seconde de départ (30 premières lignes) :"
  grep -oE 'KO [^"]*' "$out" | sed -E 's/^KO [0-9-]+T([0-9:]{8})[^ ]* /\1  /' | sort | uniq -c | head -30
fi
grep -vE 'msg="KO |thresholds on metrics' "$out"
# La version testée doit avoir répondu à k6.
answered=0
if grep -qE "^ +réponses $VERSION " "$out"; then answered=1; fi
if [ "$load" -ne 0 ] || [ "$bump" -ne 0 ] || [ "$done_in_time" -ne 1 ] || [ "$answered" -ne 1 ]; then
  echo "RÉSULTAT : ÉCHEC (k6=$load, publication=$bump, terminé pendant la charge=$done_in_time, $VERSION a répondu=$answered)"
  exit 1
fi
if [ "$EXPECT_ZERO" = 1 ]; then
  echo "RÉSULTAT : zéro requête perdue pendant la montée de $VERSION"
else
  echo "RÉSULTAT : $VERSION retirée par le canary ; part d'erreurs ci-dessus"
fi
