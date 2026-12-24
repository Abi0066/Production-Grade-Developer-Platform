# shellcheck shell=bash
# Les variables définies ici sont lues par les scripts qui chargent ce
# fichier : analysé seul, shellcheck les croirait inutilisées (SC2034).
# shellcheck disable=SC2034
#
# lib.sh — Réglages et fonctions communs aux scripts du projet.
#
# Chaque script le charge avec :
#   source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
#
# Le nom du cluster, le namespace et la détection du runtime n'y sont écrits
# qu'une fois. Les noms d'images, eux, sont lus dans les manifests : c'est là
# qu'on change une version, et les scripts suivent sans rien modifier.

CLUSTER_NAME="platform"
NAMESPACE="aiops"
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# Le préfixe des messages est le nom du script : [up], [setup]...
LOG_PREFIX="$(basename "$0" .sh)"
log()  { printf '\033[0;36m[%s]\033[0m %s\n' "$LOG_PREFIX" "$*"; }
warn() { printf '\033[0;33m[%s]\033[0m %s\n' "$LOG_PREFIX" "$*"; }
die()  { printf '\033[0;31m[%s]\033[0m %s\n' "$LOG_PREFIX" "$*" >&2; exit 1; }

# ---------------------------------------------------------------------------
# Runtime de conteneurs
# ---------------------------------------------------------------------------
# podman en priorité, docker en secours. CONTAINER_RUNTIME force le choix (la
# CI l'utilise pour prendre docker). kind doit savoir quel runtime piloter :
# KIND_EXPERIMENTAL_PROVIDER le lui indique.
detect_runtime() {
    RUNTIME="${CONTAINER_RUNTIME:-}"
    if [[ -z "$RUNTIME" ]]; then
        if command -v podman >/dev/null 2>&1; then
            RUNTIME="podman"
        elif command -v docker >/dev/null 2>&1; then
            RUNTIME="docker"
        else
            die "Aucun runtime de conteneurs (podman ou docker) trouvé."
        fi
    fi
    if [[ "$RUNTIME" == "podman" ]]; then
        export KIND_EXPERIMENTAL_PROVIDER=podman
    fi
}

# ---------------------------------------------------------------------------
# Images
# ---------------------------------------------------------------------------
# Image du premier conteneur d'un manifest.
image_in() {
    awk '$1 == "image:" { print $2; exit }' "$REPO_ROOT/$1"
}

# k6, pour scripts/load-test.sh et sa vérification dans scripts/validate.sh.
K6_IMAGE="docker.io/grafana/k6:2.4.0@sha256:d41bb79cd8de5a7ad619b53570e3712633e8bff0937010a5c6c57a4747e7a276"

# Clé de scellement de Sealed Secrets : hors du dépôt, jamais dans Git.
# Voir scripts/seal-secrets.sh.
SEALING_KEY_DIR="${SEALING_KEY_DIR:-$HOME/.config/production-grade-platform/sealed-secrets}"
SEALING_CERT="$REPO_ROOT/bootstrap/sealing-cert.crt"

# Secrets du projet : nom, et clé lue par ses consommateurs. Scellés dans Git
# par scripts/seal-secrets.sh, ou créés par up.sh en mode visiteur.
PLATFORM_SECRETS=(
    "aiops-webhook-token token"      # Alertmanager -> agent (en-tête Bearer)
    "aiops-grafana-admin password"   # compte admin de Grafana
)

# Empreinte SHA-256 de la clé publique d'un certificat : compare deux
# certificats sans rien afficher de secret.
# Échoue (au lieu de hacher une entrée vide) si le certificat est illisible.
pubkey_fingerprint() {
    local pub
    pub="$(openssl x509 -in "$1" -noout -pubkey)" || die "Certificat illisible : $1"
    printf '%s\n' "$pub" | openssl sha256 | awk '{ print $NF }'
}

# Notre image, publiée et signée sur GHCR (make build la construit pour des
# essais hors du cluster).
# orders-api vient de son propre dépôt : c'est une image tierce ici.
# Le manifest épingle le digest signé (tag@sha256:...) ; construire et charger
# une image se fait par le tag seul.
AGENT_IMAGE_REF="$(image_in gitops/aiops/aiops-agent.yaml)"
AGENT_IMAGE="${AGENT_IMAGE_REF%@*}"

# Images publiques du cluster : toutes celles des manifests, sauf la nôtre.
#
# La nôtre porte un nom de registre (ghcr.io/...) : sans cette exclusion, elle
# serait tirée comme une image tierce au lieu d'être construite par
# `make build`.
third_party_images() {
    find "$REPO_ROOT/gitops" -name '*.yaml' -exec \
        awk -v ours="$AGENT_IMAGE $AGENT_IMAGE_REF" '
            BEGIN { n = split(ours, a, " "); for (i = 1; i <= n; i++) keep[a[i]] = 1 }
            $1 == "image:" && $2 !~ /^localhost\// && !($2 in keep) { print $2 }
        ' {} + | sort -u
}

# ---------------------------------------------------------------------------
# Cluster
# ---------------------------------------------------------------------------
cluster_exists() {
    kind get clusters 2>/dev/null | grep -qx "$CLUSTER_NAME"
}

# kind charge une image dans tous les nœuds à la fois : le control-plane
# (<cluster>-control-plane) suffit pour savoir si elle y est déjà.
node_has_image() {
    "$RUNTIME" exec "${CLUSTER_NAME}-control-plane" crictl inspecti "$1" >/dev/null 2>&1
}

# Copie une image de l'hôte dans le nœud kind.
#
# `kind load docker-image` appelle la commande `docker` en dur, même quand kind
# pilote podman. On passe donc par une archive : `$RUNTIME save` l'écrit et
# `kind load image-archive` l'importe dans le containerd du nœud. Les deux
# runtimes suivent le même chemin, sans adaptateur.
#
# Une image déjà présente dans le nœud n'est pas rechargée : un tag épinglé
# désigne toujours la même image. --force recharge quand même ; c'est le cas
# de nos images, reconstruites sous le même tag.
#
# Le corps entre parenthèses s'exécute dans un sous-shell : le trap qui
# supprime l'archive ne concerne que cette fonction.
load_image() (
    image="$1"
    if [[ "${2:-}" != "--force" ]] && node_has_image "$image"; then
        log "Déjà dans le nœud : $image"
        exit 0
    fi
    # /var/tmp est sur disque, alors que /tmp est souvent en mémoire (tmpfs) :
    # l'archive d'Ollama pèse plusieurs Go.
    dir="$(mktemp -d "${TMPDIR:-/var/tmp}/aiops-image.XXXXXX")"
    trap 'rm -r -- "$dir"' EXIT
    log "Chargement de $image dans le nœud..."
    "$RUNTIME" save -o "$dir/image.tar" "$image"
    kind load image-archive "$dir/image.tar" --name "$CLUSTER_NAME"
)

# ---------------------------------------------------------------------------
# Préparation du cluster (up.sh)
# ---------------------------------------------------------------------------
# Crée le cluster s'il n'existe pas, pointe kubectl dessus et y charge les
# images déjà présentes sur l'hôte : un cluster recréé démarre sans retélécharger
# Ollama ni les images de la plateforme. Argo CD applique ensuite les
# manifests depuis Git.
prepare_cluster() {
    local image

    # Les images du projet viennent du registre : le kubelet tire l'image
    # signée par son digest (phase 5), une copie locale ne servirait pas.
    if cluster_exists; then
        log "Le cluster '$CLUSTER_NAME' existe déjà."
    else
        log "Création du cluster '$CLUSTER_NAME'..."
        kind create cluster --name "$CLUSTER_NAME" \
            --config "$REPO_ROOT/cluster/kind-config.yaml" --wait 180s
    fi

    # Le contexte kubectl doit pointer sur notre cluster.
    kubectl config use-context "kind-${CLUSTER_NAME}" >/dev/null

    # Les images publiques que l'hôte n'a pas encore (make build ne les a pas
    # tirées) seront tirées par le kubelet.
    log "Chargement des images dans le nœud..."
    while read -r image; do
        if "$RUNTIME" image inspect "$image" >/dev/null 2>&1; then
            load_image "$image"
        fi
    done < <(third_party_images)
}

# Les adresses à retenir, affichées à la fin d'un déploiement.
print_access() {
    log "Argo CD     :  kubectl -n argocd port-forward svc/argocd-server 8081:443"
    log "               puis https://localhost:8081 (admin / make argocd-password)"
    log "orders-api  : curl -H 'Host: orders.local' http://localhost:8080/api/orders"
    log "Prometheus  : http://localhost:30093"
    log "Grafana     : http://localhost:30094  (admin / make grafana-password)"
    log
    log "Agent IA        :  kubectl -n $NAMESPACE port-forward svc/aiops-agent 8080"
    log
    log "Tester un crash :  make demo-crash   (un pod d'orders-api)"
    log "Tester un OOM   :  make demo-oom"
    log "Voir les logs   :  kubectl -n orders logs -l app=orders-api --prefix"
    log "Logs de l'agent :  kubectl -n $NAMESPACE logs -l app=aiops-agent -f"
}
