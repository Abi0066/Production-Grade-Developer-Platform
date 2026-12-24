#!/usr/bin/env bash
#
# validate.sh — Vérifie l'infrastructure du projet, sans cluster.
#
#   scripts shell              -> shellcheck
#   Dockerfiles                -> hadolint
#   Prometheus (config, règles d'alerte, requête d'analyse canary et leurs
#   tests)                     -> promtool
#   Alertmanager               -> amtool
#   manifests de gitops/       -> kustomize build + kubeconform (schéma de
#                                 l'API, clés en double), objets Argo CD et
#                                 Argo Rollouts compris
#   manifests tiers distants   -> empreinte SHA-256 (check-upstream-manifests.sh)
#   modules Terraform          -> terraform fmt + validate + test (plan contre un
#                                 AWS simulé, sans compte), tflint
#   Dockerfiles, IaC, manifests -> trivy config (durcissement)
#   secrets en clair            -> trivy fs --scanners secret
#   test de charge             -> k6 inspect
#   workflows GitHub Actions   -> actionlint
#
# Chaque outil tourne dans un conteneur, à une version épinglée : rien à
# installer, et le même résultat en local (make validate) et dans la CI.
# Toutes les vérifications s'exécutent, puis le script échoue s'il y a eu au
# moins un échec : on voit tous les problèmes d'un coup.
#
set -euo pipefail
# shellcheck source=bootstrap/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/../bootstrap/lib.sh"
cd "$REPO_ROOT"

detect_runtime

# promtool et amtool viennent des images déployées : on valide avec la
# version même qui lira ces fichiers dans le cluster.
PROMETHEUS_IMAGE="$(image_in gitops/observability/prometheus/prometheus.yaml)"
ALERTMANAGER_IMAGE="$(image_in gitops/observability/alertmanager/alertmanager-deployment.yaml)"
SHELLCHECK_IMAGE="docker.io/koalaman/shellcheck:v0.11.0"
HADOLINT_IMAGE="docker.io/hadolint/hadolint:v2.15.1"
KUBECONFORM_IMAGE="ghcr.io/yannh/kubeconform:v0.8.0"
KUSTOMIZE_IMAGE="registry.k8s.io/kustomize/kustomize:v5.8.2"
TERRAFORM_IMAGE="docker.io/hashicorp/terraform:1.16.7"
TFLINT_IMAGE="ghcr.io/terraform-linters/tflint:v0.66.0@sha256:65b9944a9274c4989492c1d79998c2801664bf8a55fddb4bd3a9e6d73a006ddc"
# Même version que dans infra-ci (scan des images).
TRIVY_IMAGE="docker.io/aquasec/trivy:0.76.2"
ACTIONLINT_IMAGE="docker.io/rhysd/actionlint:1.7.12"

# Le dépôt est monté en lecture seule : aucun outil ne peut le modifier.
# label=disable : sous SELinux (Fedora), un conteneur n'a pas le droit de
# lire un répertoire personnel monté ; sans SELinux, l'option est ignorée.
run() {
    "$RUNTIME" run --rm --security-opt label=disable \
        -v "$REPO_ROOT:/src:ro" -w /src "$@"
}

FAILED=()
check() {
    local name="$1"
    shift
    log "--- $name"
    if "$@"; then
        log "OK : $name"
    else
        warn "ÉCHEC : $name"
        FAILED+=("$name")
    fi
}

# -x : suit le `source` de lib.sh, pour connaître ses variables et fonctions.
check "shellcheck" run "$SHELLCHECK_IMAGE" -x bootstrap/*.sh scripts/*.sh

check "hadolint" run "$HADOLINT_IMAGE" hadolint agent/Dockerfile

# --syntax-only : la configuration référence des fichiers qui n'existent que
# dans le pod (jeton et certificat du ServiceAccount).
check "promtool check config" run --entrypoint promtool "$PROMETHEUS_IMAGE" \
    check config --syntax-only gitops/observability/prometheus/config.yaml
check "promtool check rules" run --entrypoint promtool "$PROMETHEUS_IMAGE" \
    check rules gitops/observability/prometheus/rules/alerts.yaml
check "promtool test rules" run --entrypoint promtool "$PROMETHEUS_IMAGE" \
    test rules gitops/observability/prometheus/tests/alerts_test.yaml \
    tests/promql/analysis_test.yaml

# yaml_blocks <fichier> <clé> : chaque bloc littéral `<clé>: |` du fichier,
# sur une ligne, sans espaces. Assez pour comparer deux requêtes PromQL.
yaml_blocks() {
    awk -v key="$2" '
        function flush() { if (inb) { print buf; inb = 0; buf = "" } }
        {
            match($0, /^ */); ind = RLENGTH
            if (inb && $0 !~ /^ *$/ && ind <= kind) flush()
            if (inb) { line = $0; gsub(/[ \t]/, "", line); buf = buf line; next }
            # Indentation de la clé elle-même : celle du tiret + 2 sous `- `.
            if ($0 ~ "^ *(- )?" key ": *[|]") { match($0, /^ *(- )?/); inb = 1; kind = RLENGTH; buf = "" }
        }
        END { flush() }' "$1"
}

# Les tests de tests/promql/ recopient la requête de taux de succès de
# l'AnalysisTemplate (la première `query`), avec le hash du canary remplacé
# par "canary". Une requête modifiée d'un seul côté ferait passer les tests
# sur une requête que le cluster n'exécute plus.
analysis_query_in_sync() {
    local want got
    want="$(yaml_blocks gitops/apps/orders-api/analysis-template.yaml query | head -1)"
    want="${want//'{{args.canary-hash}}'/canary}"
    got="$(yaml_blocks tests/promql/analysis_test.yaml expr | sort -u)"
    if [[ -z "$want" || "$got" != "$want" ]]; then
        warn "Requête de l'AnalysisTemplate : ${want:-introuvable}"
        warn "Requête(s) des tests          : ${got:-introuvable}"
        return 1
    fi
}
check "requête d'analyse canary = tests promtool" analysis_query_in_sync

check "amtool check-config" run --entrypoint amtool "$ALERTMANAGER_IMAGE" \
    check-config gitops/observability/alertmanager/alertmanager.yaml

# On valide ce qui sera réellement appliqué : le rendu par kustomize de
# chaque dossier que synchronise une application Argo CD, avec les ConfigMaps
# générées et leurs noms à empreinte. Valider les fichiers un par un
# laisserait passer un manifest oublié dans un kustomization.yaml, ou un
# fichier de configuration introuvable. kubeconform lit le rendu sur son
# entrée standard (-i).
# -strict refuse les champs inconnus et les clés en double, qu'un
# `kubectl apply` ignorerait sans rien dire.
#
# Les objets d'Argo CD (Application) et d'Argo Rollouts (Rollout,
# AnalysisTemplate) ne font pas partie de l'API standard : kubeconform n'a pas
# leur schéma par défaut. Le catalogue communautaire CRDs-catalog les publie,
# épinglé ici à un commit pour que la validation ne change pas sans nous.
CRDS_CATALOG="https://raw.githubusercontent.com/datreeio/CRDs-catalog/501527ab9c40c827144c8f45945b25a023e344ce"
# Les CustomResourceDefinition elles-mêmes (celles d'Argo Rollouts) n'ont pas
# de schéma dans le catalogue par défaut de kubeconform : elles viennent telles
# quelles de la release auditée (empreinte vérifiée plus bas), on les saute.
kubeconform_stdin() {
    run -i "$KUBECONFORM_IMAGE" -strict -summary \
        -skip CustomResourceDefinition \
        -schema-location default \
        -schema-location "$CRDS_CATALOG/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json"
}
# Les dossiers de gitops/platform/ ne contiennent qu'une ressource distante :
# kustomize la télécharge, comme le fera le repo-server d'Argo CD.
validate_render() {
    run "$KUSTOMIZE_IMAGE" build "$1" | kubeconform_stdin
}
for dir in gitops/applications gitops/platform/* gitops/observability gitops/aiops gitops/apps/* policies; do
    check "kustomize build + kubeconform ($dir)" validate_render "$dir"
done
# L'application racine n'est pas un dossier kustomize : up.sh l'applique
# après avoir remplacé __GITOPS_REVISION__.
validate_file() {
    kubeconform_stdin < "$1"
}
check "kubeconform (gitops/root-app.yaml)" validate_file gitops/root-app.yaml

check "manifests tiers (empreintes)" "$REPO_ROOT/scripts/check-upstream-manifests.sh"

# terraform init écrit dans le répertoire (.terraform/) : on travaille sur
# une copie, à l'intérieur du conteneur. init télécharge le provider AWS
# (~100 Mo) ; -backend=false évite tout accès à un état distant.
# terraform test construit le plan avec un AWS simulé (tests/plan.tftest.hcl) :
# ni compte, ni identifiants, ni coût.
check "terraform" run --entrypoint sh "$TERRAFORM_IMAGE" -c '
    set -e
    terraform fmt -check -recursive -diff terraform
    cp -r terraform /tmp/tf
    cd /tmp/tf/environments/dev
    terraform init -backend=false -input=false >/dev/null
    terraform validate
    terraform test -no-color'

check "tflint" run "$TFLINT_IMAGE" --recursive --no-color

# Scan de configuration : Dockerfiles, Terraform et manifests Kubernetes.
# Ce n'est pas un scan de vulnérabilités (celui-là tourne sur les images dans
# infra-ci), c'est un scan de durcissement : conteneur privilégié, rootfs
# inscriptible, subnet public, etc. Les exceptions justifiées sont dans
# .trivyignore.yaml, avec une date d'expiration. --tf-vars active EKS : sans
# lui, le module n'a aucune ressource et Trivy ne le regarde pas.
check "trivy config" run --entrypoint trivy "$TRIVY_IMAGE" config \
    --severity HIGH,CRITICAL --exit-code 1 -q \
    --ignorefile /src/.trivyignore.yaml \
    --tf-vars terraform/environments/dev/example.tfvars .

# Scan de secrets (phase 5) : clés privées, jetons GitHub ou AWS, mots de
# passe... dans l'arbre de travail (en CI : le checkout, donc les fichiers
# suivis ; l'historique Git n'est pas scanné). Aucun fichier d'exceptions : un
# secret trouvé fait échouer la CI. Les secrets du cluster ne sont pas dans Git
# (Secrets créés à l'amorçage, puis Sealed Secrets).
check "trivy fs (secrets)" run --entrypoint trivy "$TRIVY_IMAGE" fs \
    --scanners secret --exit-code 1 -q .

# k6 inspect charge le test de charge sans l'exécuter : syntaxe, scénario, seuils.
check "k6 inspect" run "$K6_IMAGE" inspect tests/k6/zero-downtime.js

# actionlint vérifie la syntaxe des workflows, les expressions ${{ }} et,
# avec le shellcheck embarqué dans l'image, les scripts des étapes `run:`.
# Sans argument, actionlint trouve les workflows depuis la racine du dépôt
# git (/src).
check "actionlint" run "$ACTIONLINT_IMAGE" -no-color

echo
if [[ ${#FAILED[@]} -gt 0 ]]; then
    die "${#FAILED[@]} vérification(s) en échec : ${FAILED[*]}"
fi
log "Toutes les vérifications sont passées."
