#!/usr/bin/env bash
#
# seal-secrets.sh — Clé de scellement et SealedSecrets du projet.
#
# Sealed Secrets (phase 5) remplace ensure-secrets.sh : les Secrets du projet
# sont dans Git, chiffrés avec la clé publique du contrôleur. Seul un cluster
# qui détient la clé privée sait les déchiffrer.
#
# La clé privée ne quitte pas cette machine et n'entre jamais dans le dépôt :
#   $SEALING_KEY_DIR/tls.key   (dossier 0700, fichiers 0600)
#   défaut : ~/.config/production-grade-platform/sealed-secrets
# bootstrap/up.sh la charge dans le cluster avant Argo CD. Sauvegarder ce
# dossier : sans lui, les SealedSecrets de Git ne se déchiffrent plus.
#
# Ce script :
#   1. crée la clé si elle manque (RSA 4096, certificat de 10 ans) et copie le
#      certificat PUBLIC dans bootstrap/sealing-cert.crt ;
#   2. scelle chaque Secret absent de gitops/observability/secrets/. La valeur
#      vient d'openssl rand et va directement, par un tube, de kubectl à
#      kubeseal : elle n'est ni affichée ni écrite sur le disque.
#
# Variables :
#   NEW_KEY=1  autorise une nouvelle clé quand $SEALING_KEY_DIR est vide (un
#              fork, ou une clé perdue) ; tous les Secrets sont alors rescellés
#              avec de nouvelles valeurs. À committer et pousser ensuite.
#   RESEAL=1   rescelle tous les Secrets avec de nouvelles valeurs (rotation).
#
# Lire une valeur en local : make grafana-password (depuis le cluster).
#
set -euo pipefail
# shellcheck source=bootstrap/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/../bootstrap/lib.sh"
cd "$REPO_ROOT"
export PATH="$HOME/.local/bin:$PATH"

NAMESPACE="aiops"
OUT_DIR="gitops/observability/secrets"
# Nom du Secret et clé lue par ses consommateurs.
SECRETS=(
    "aiops-webhook-token token"      # Alertmanager -> agent (en-tête Bearer)
    "aiops-grafana-admin password"   # compte admin de Grafana
)

command -v kubeseal >/dev/null || die "kubeseal introuvable (v0.41.2 dans ~/.local/bin)."
umask 077

key="$SEALING_KEY_DIR/tls.key"
crt="$SEALING_KEY_DIR/tls.crt"
reseal="${RESEAL:-0}"

if [[ ! -f "$key" ]]; then
    [[ "${NEW_KEY:-0}" == "1" ]] || die "Pas de clé dans $SEALING_KEY_DIR. Restaurer la sauvegarde, ou NEW_KEY=1 pour en créer une."
    log "Nouvelle clé de scellement dans $SEALING_KEY_DIR."
    mkdir -p "$SEALING_KEY_DIR"
    chmod 700 "$SEALING_KEY_DIR"
    # Générée à côté puis renommée : une génération interrompue ne laisse
    # jamais une clé à moitié écrite sous le nom attendu.
    gen="$(mktemp -d "$SEALING_KEY_DIR/.new.XXXXXX")"
    trap 'rm -rf "$gen"' EXIT
    openssl req -x509 -nodes -newkey rsa:4096 -days 3650 \
        -subj "/CN=sealed-secret/O=production-grade-platform" \
        -keyout "$gen/tls.key" -out "$gen/tls.crt" 2>"$gen/openssl.err" ||
        die "openssl req a échoué : $(cat "$gen/openssl.err")"
    chmod 600 "$gen/tls.key" "$gen/tls.crt"
    mv "$gen/tls.crt" "$crt"
    mv "$gen/tls.key" "$key"
    cp "$crt" "$SEALING_CERT"
    chmod 644 "$SEALING_CERT"
    reseal=1
elif [[ ! -f "$SEALING_CERT" ]]; then
    cp "$crt" "$SEALING_CERT"
    chmod 644 "$SEALING_CERT"
else
    local_fp="$(pubkey_fingerprint "$crt")"
    repo_fp="$(pubkey_fingerprint "$SEALING_CERT")"
    [[ "$local_fp" == "$repo_fp" ]] ||
        die "La clé de $SEALING_KEY_DIR ne correspond pas à bootstrap/sealing-cert.crt. Restaurer la bonne clé, ou (fork) NEW_KEY=1 SEALING_KEY_DIR=<dossier vide> make seal-secrets."
fi

mkdir -p "$OUT_DIR"
for entry in "${SECRETS[@]}"; do
    read -r name field _ <<<"$entry"
    out="$OUT_DIR/$name.yaml"
    if [[ -f "$out" && "$reseal" != "1" ]]; then
        log "$out existe : conservé (RESEAL=1 pour le refaire)."
        continue
    fi
    tmp="$(mktemp "$OUT_DIR/.$name.XXXXXX")"
    trap 'rm -f "$tmp"; if [[ -n "${gen:-}" ]]; then rm -rf "$gen"; fi' EXIT
    {
        echo "# Généré par scripts/seal-secrets.sh : Secret $name (clé $field),"
        echo "# chiffré pour la clé de bootstrap/sealing-cert.crt. Portée strict :"
        echo "# déchiffrable seulement sous ce nom, dans le namespace $NAMESPACE."
        openssl rand -hex 32 | tr -d '\n' |
            kubectl create secret generic "$name" -n "$NAMESPACE" \
                --from-file="$field=/dev/stdin" --dry-run=client -o json |
            kubeseal --cert "$SEALING_CERT" --scope strict --format yaml
    } >"$tmp"
    chmod 644 "$tmp"
    mv "$tmp" "$out"
    log "Scellé : $out"
done

log "Terminé. Committer bootstrap/sealing-cert.crt et $OUT_DIR/ ; aucune valeur affichée."
