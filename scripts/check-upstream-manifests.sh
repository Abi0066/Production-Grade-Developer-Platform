#!/usr/bin/env bash
#
# check-upstream-manifests.sh — Vérifie que les manifests tiers que Argo CD
# télécharge (ressources distantes des kustomizations de gitops/platform/)
# n'ont pas changé depuis leur audit.
#
# Chaque kustomization porte, en commentaire, l'empreinte SHA-256 du fichier
# audité. Une release republiée sous le même tag fait échouer ce contrôle :
# il faut alors refaire l'audit avant de mettre l'empreinte à jour.

set -euo pipefail
# shellcheck source=bootstrap/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/../bootstrap/lib.sh"
cd "$REPO_ROOT"

failed=0
for k in gitops/platform/*/kustomization.yaml; do
    url=$(awk '$1 == "-" && $2 ~ /^https:\/\// { print $2; exit }' "$k")
    expected=$(awk '/SHA-256 du fichier/ { getline; gsub(/[# ]/, ""); print; exit }' "$k")
    [[ -n "$url" ]] || continue
    [[ -n "$expected" ]] || { warn "$k : ressource distante sans empreinte."; failed=1; continue; }
    actual=$(curl -fsSL --retry 3 "$url" | sha256sum | cut -d' ' -f1)
    if [[ "$actual" == "$expected" ]]; then
        log "OK : $url"
    else
        warn "ÉCHEC : $url ($actual au lieu de $expected)"
        failed=1
    fi
done
exit "$failed"
