#!/usr/bin/env bash
# Lance tests/k6/zero-downtime.js contre la passerelle locale (127.0.0.1:8080),
# dans un conteneur à version épinglée : rien à installer sur l'hôte.
#
#   DURATION=90s RATE=50 EXPECT_ZERO=1 ./scripts/load-test.sh
#
# Code de sortie : celui de k6 (99 si un seuil est dépassé).
set -euo pipefail
# shellcheck source=bootstrap/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/../bootstrap/lib.sh"
detect_runtime

# --pull : télécharge l'image si besoin, sans lancer la charge. Les tests de
# drain et de release l'appellent d'abord, sinon la charge partirait en retard.
if [[ "${1:-}" == "--pull" ]]; then
    "$RUNTIME" image inspect "$K6_IMAGE" >/dev/null 2>&1 || "$RUNTIME" pull -q "$K6_IMAGE"
    exit
fi

# k6 écrit un avertissement par requête en échec : le résumé les compte déjà, on
# les retire de la sortie. Le code de k6 est conservé (pipefail).
# --network host : la passerelle n'écoute que sur le 127.0.0.1 de l'hôte.
# K6_NAME : nom du conteneur, pour pouvoir l'arrêter (scripts/demo-canary.sh).
"$RUNTIME" run --rm ${K6_NAME:+--name "$K6_NAME"} --network host --security-opt label=disable \
    --cap-drop ALL --read-only \
    -v "$REPO_ROOT/tests/k6:/tests:ro" \
    -e RATE="${RATE:-50}" -e DURATION="${DURATION:-90s}" \
    -e EXPECT_ZERO="${EXPECT_ZERO:-1}" -e K6_NO_USAGE_REPORT=true \
    "$K6_IMAGE" run --quiet --no-color /tests/zero-downtime.js 2>&1 \
    | { grep -v 'msg="Request Failed"' || true; }
