#!/usr/bin/env bash
#
# up.sh — Amorçage de la plateforme : le seul geste manuel.
#
# 1. Crée le cluster kind (cluster/kind-config.yaml) et y charge les images
#    déjà présentes sur l'hôte.
# 2. Charge la clé de scellement de Sealed Secrets (hors du dépôt) : le
#    contrôleur, installé ensuite par Argo CD, déchiffre les SealedSecrets
#    de Git avec elle. Sans clé (clone neuf), mode visiteur : Secrets
#    aléatoires créés dans le cluster, rien à forker ni à committer.
# 3. Installe Argo CD, version épinglée, manifest vérifié par SHA-256, et
#    ajoute ses règles de santé (bootstrap/argocd-cm-patch.yaml).
# 4. Applique l'application racine (gitops/root-app.yaml) : Argo CD déploie
#    ensuite tout le reste depuis Git.
#
# Idempotent : relancé sur un cluster existant, il réapplique seulement ce
# qui manque.
#
# Variables :
#   GITOPS_REVISION  branche, tag ou commit que suit Argo CD (défaut : main).
#                    Pour tester une branche poussée avant sa fusion.

set -euo pipefail
# shellcheck source=bootstrap/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
cd "$REPO_ROOT"

ARGOCD_VERSION="v3.6.2"
# Empreinte de manifests/install.yaml au tag ci-dessus. Un manifest différent
# (tag déplacé, téléchargement altéré) arrête l'amorçage.
ARGOCD_SHA256="c948064d38294d857712ef78444768749a14293613098932f8533e37d067a2a2"
GITOPS_REVISION="${GITOPS_REVISION:-main}"

k() { kubectl --context "kind-${CLUSTER_NAME}" "$@"; }

# ---------------------------------------------------------------------------
# 0. Limites du noyau
# ---------------------------------------------------------------------------
# Trois nœuds kind, containerd et le repo-server d'Argo CD consomment des
# instances inotify. À 128 (valeur par défaut), des pods échouent avec
# « too many open files » et les OOMKill remontent comme « Error ». La
# correction demande root : on l'affiche au lieu de la lancer.
check_inotify() {
    local instances watches
    instances=$(cat /proc/sys/fs/inotify/max_user_instances)
    watches=$(cat /proc/sys/fs/inotify/max_user_watches)
    if (( instances < 1024 || watches < 524288 )); then
        warn "Limites inotify basses (instances=${instances}, watches=${watches})."
        warn "À lancer une fois, avec root :"
        warn "    sudo sysctl -w fs.inotify.max_user_instances=1024 fs.inotify.max_user_watches=524288"
        warn "    printf 'fs.inotify.max_user_instances=1024\\nfs.inotify.max_user_watches=524288\\n' | sudo tee /etc/sysctl.d/99-kind.conf"
        if [[ "${IGNORE_INOTIFY:-}" != "1" ]]; then
            die "Arrêt : relancer après la commande ci-dessus (ou IGNORE_INOTIFY=1 pour passer outre)."
        fi
    fi
}

# ---------------------------------------------------------------------------
# 2. Clé de scellement, ou mode visiteur
# ---------------------------------------------------------------------------
# La clé privée vit dans $SEALING_KEY_DIR (0700/0600), jamais dans Git. Elle
# entre dans kube-system avec le label que le contrôleur Sealed Secrets lit au
# démarrage. Son contenu passe par un tube, sans être affiché.
load_sealing_key() {
    local key="$SEALING_KEY_DIR/tls.key" crt="$SEALING_KEY_DIR/tls.crt"
    if [[ ! -e "$key" && ! -e "$crt" ]]; then
        VISITOR=1
        create_visitor_secrets
        return 0
    fi
    [[ -f "$key" && -f "$crt" ]] ||
        die "Clé de scellement incomplète dans $SEALING_KEY_DIR : restaurer sa sauvegarde."
    local local_fp repo_fp
    local_fp="$(pubkey_fingerprint "$crt")"
    repo_fp="$(pubkey_fingerprint "$SEALING_CERT")"
    if [[ "$local_fp" != "$repo_fp" ]]; then
        die "La clé de $SEALING_KEY_DIR ne correspond pas à bootstrap/sealing-cert.crt."
    fi
    # Un Secret sans SealedSecret propriétaire vient du mode visiteur : le
    # contrôleur refuserait de le remplacer.
    if [[ "$(k -n "$NAMESPACE" get secret aiops-grafana-admin --ignore-not-found \
        -o jsonpath='{.metadata.name}:{.metadata.ownerReferences[0].kind}')" == "aiops-grafana-admin:" ]]; then
        die "Ce cluster a été créé en mode visiteur : make down, puis make up."
    fi
    if k -n kube-system get secret sealed-secrets-key-platform >/dev/null 2>&1; then
        log "Clé de scellement déjà dans le cluster."
        return 0
    fi
    log "Chargement de la clé de scellement dans kube-system."
    k -n kube-system create secret tls sealed-secrets-key-platform \
        --cert="$crt" --key="$key" --dry-run=client -o yaml |
        k label --local -f - sealedsecrets.bitnami.com/sealed-secrets-key=active -o yaml |
        k create -f - >/dev/null
}

# Mode visiteur : seul le propriétaire du dépôt sait déchiffrer les
# SealedSecrets de Git. Un clone neuf reçoit donc des Secrets aléatoires, créés
# directement dans son cluster, et apply_root_app retire les SealedSecrets de
# ce qu'Argo CD déploie. Les valeurs passent par un tube, sans être affichées.
VISITOR=0
create_visitor_secrets() {
    local entry name field
    warn "Pas de clé de scellement dans $SEALING_KEY_DIR : mode visiteur."
    warn "Des Secrets aléatoires sont créés dans ce cluster, à la place de ceux de Git."
    if k -n kube-system get secret sealed-secrets-key-platform >/dev/null 2>&1; then
        die "Ce cluster utilise une clé de scellement : la restaurer, ou make down avant le mode visiteur."
    fi
    k apply -f gitops/observability/namespace.yaml >/dev/null
    for entry in "${PLATFORM_SECRETS[@]}"; do
        read -r name field _ <<<"$entry"
        if k -n "$NAMESPACE" get secret "$name" >/dev/null 2>&1; then
            continue
        fi
        openssl rand -hex 32 | tr -d '\n' |
            k -n "$NAMESPACE" create secret generic "$name" --from-file="$field=/dev/stdin" >/dev/null
    done
}

# ---------------------------------------------------------------------------
# 3. Argo CD
# ---------------------------------------------------------------------------
install_argocd() {
    local dir
    dir="$(mktemp -d)"
    # Un trap RETURN survit à la fonction qui le pose : il se retire lui-même,
    # sinon il se redéclenche au retour de main() et fait échouer le script.
    # shellcheck disable=SC2064
    trap "rm -rf -- '$dir'; trap - RETURN" RETURN
    log "Installation d'Argo CD ${ARGOCD_VERSION}..."
    curl -fsSL --retry 3 -o "$dir/install.yaml" \
        "https://raw.githubusercontent.com/argoproj/argo-cd/${ARGOCD_VERSION}/manifests/install.yaml"
    echo "${ARGOCD_SHA256}  $dir/install.yaml" | sha256sum --check --status \
        || die "Empreinte SHA-256 inattendue pour le manifest d'Argo CD ${ARGOCD_VERSION}."
    k create namespace argocd --dry-run=client -o yaml | k apply -f - >/dev/null
    # --server-side : les CRD d'Argo CD dépassent la taille maximale de
    # l'annotation last-applied-configuration d'un apply classique.
    k apply --server-side --force-conflicts -n argocd -f "$dir/install.yaml" >/dev/null
    # Le repo-server meurt sur « couldn't initialize inotify » quand le
    # trousseau GPG ouvre son propre watcher. Il ne sert pas ici (aucune
    # vérification de signature de commit).
    k -n argocd set env deploy/argocd-repo-server ARGOCD_GPG_ENABLED=false >/dev/null
    k -n argocd rollout status deploy/argocd-repo-server --timeout=300s
    k -n argocd rollout status deploy/argocd-server --timeout=300s
    k -n argocd rollout status statefulset/argocd-application-controller --timeout=300s
    # Règles de santé (Application, ImageValidatingPolicy) : sans elles, les
    # sync waves n'attendent rien. Voir le fichier pour le détail.
    k -n argocd patch configmap argocd-cm --type merge \
        --patch-file "$REPO_ROOT/bootstrap/argocd-cm-patch.yaml" >/dev/null
}

# ---------------------------------------------------------------------------
# 4. Application racine
# ---------------------------------------------------------------------------
# La révision suivie est écrite dans l'application racine et, par un patch
# kustomize, dans chaque application fille : toute la plateforme suit la même
# révision de Git.
apply_root_app() {
    log "Application racine : révision '${GITOPS_REVISION}' de Git."
    sed "s|__GITOPS_REVISION__|${GITOPS_REVISION}|g" gitops/root-app.yaml |
        if ((VISITOR)); then
            k patch --local -f - --type json --patch-file bootstrap/visitor-patch.yaml -o yaml
        else
            cat
        fi | k apply -f - >/dev/null
}

# Attend que toutes les applications soient Synced et Healthy. Au premier
# démarrage, Ollama télécharge son modèle : jusqu'à 20 min.
wait_for_apps() {
    local deadline=$((SECONDS + 1500)) not_ready
    log "Attente des applications Argo CD (Synced + Healthy, jusqu'à 25 min)..."
    while (( SECONDS < deadline )); do
        not_ready=$(k -n argocd get applications.argoproj.io -o \
            jsonpath='{range .items[*]}{.metadata.name}{" "}{.status.sync.status}{" "}{.status.health.status}{"\n"}{end}' \
            | awk '$2 != "Synced" || $3 != "Healthy"')
        if [[ -z "$not_ready" ]] && (( $(k -n argocd get applications.argoproj.io --no-headers | wc -l) > 1 )); then
            k -n argocd get applications.argoproj.io
            return 0
        fi
        sleep 15
    done
    warn "Applications pas encore prêtes :"
    k -n argocd get applications.argoproj.io
    warn "Au premier démarrage, Ollama peut encore télécharger son modèle :"
    warn "    kubectl -n aiops logs deploy/ollama -c pull-model -f"
    return 1
}

main() {
    detect_runtime
    log "Runtime : $RUNTIME."
    check_inotify
    prepare_cluster
    load_sealing_key
    install_argocd
    apply_root_app
    wait_for_apps
    echo
    log "============================================================"
    log " Plateforme déployée par Argo CD depuis Git (${GITOPS_REVISION})."
    log "============================================================"
    print_access
    log "============================================================"
}

main "$@"
