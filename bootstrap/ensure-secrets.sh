#!/usr/bin/env bash
#
# ensure-secrets.sh — Crée les Secrets locaux du projet, une seule fois.
#
# Deux identifiants qui ne doivent être ni en clair dans Git, ni dans un
# manifest public :
#   - aiops-webhook-token  : jeton partagé agent <-> Alertmanager ;
#   - aiops-grafana-admin  : mot de passe admin Grafana.
#
# Idempotent : un Secret existant est CONSERVÉ. Le régénérer casserait la
# paire — Alertmanager garderait l'ancien jeton et l'agent refuserait ses
# requêtes (401) jusqu'au redémarrage des deux pods.
#
# Les valeurs ne sont jamais affichées, jamais écrites sur le disque, jamais
# versionnées. Pour lire le mot de passe Grafana en local :
#   make grafana-password
#
set -euo pipefail
# shellcheck source=bootstrap/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
cd "$REPO_ROOT"

NAMESPACE="${NAMESPACE:-aiops}"

# Contexte explicite : ne jamais écrire de Secret dans un autre cluster que
# celui de la plateforme, quel que soit le contexte courant de kubectl.
k() { kubectl --context "kind-${CLUSTER_NAME}" "$@"; }

# Le Secret est namespaced : le namespace doit exister avant lui. Argo CD le
# crée aussi (CreateNamespace=true), mais il passe APRÈS ce script.
k get namespace "$NAMESPACE" >/dev/null 2>&1 ||
    k create namespace "$NAMESPACE" --dry-run=client -o yaml |
    k apply -f - >/dev/null

# ensure_secret <nom> <clé> : crée un Secret d'une clé, valeur aléatoire.
ensure_secret() {
    local name="$1" key="$2"
    if k -n "$NAMESPACE" get secret "$name" >/dev/null 2>&1; then
        log "Secret ${name} déjà présent : valeur conservée."
        return 0
    fi
    log "Création du Secret ${name} (32 octets aléatoires)."
    k -n "$NAMESPACE" create secret generic "$name" \
        --from-literal="${key}=$(openssl rand -hex 32)" >/dev/null
}

ensure_secret aiops-webhook-token token
ensure_secret aiops-grafana-admin password

log "Secrets prêts. Valeurs non affichées, non écrites sur le disque."