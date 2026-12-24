# Production-Grade Developer Platform

Plateforme de développement **GitOps** et de **progressive delivery** sur Kubernetes,
couvrant l'infrastructure as code, le DevSecOps et une observabilité orientée
AIOps / prompt-ready.

## Objectif

Construire une plateforme complète capable d'héberger une micro-application avec :

- un déploiement **100 % automatisé**, de la modification de code jusqu'à la mise en
  production, sans étape manuelle ;
- un **zero downtime** garanti, y compris pendant les montées de version ;
- des **règles de sécurité strictes** appliquées de bout en bout, de la chaîne
  d'intégration jusqu'au runtime.

## Périmètre

| Domaine | Contenu visé |
|---|---|
| GitOps | État désiré versionné, réconciliation continue, aucune dérive manuelle tolérée |
| Progressive delivery | Livraison par étapes contrôlées avec retour arrière automatique |
| Kubernetes | Socle d'exécution de la plateforme et de la micro-application |
| Infrastructure as code | Provisionnement reproductible, revu et versionné |
| DevSecOps | Contrôles de sécurité intégrés à chaque étape du pipeline |
| Observabilité | Métriques, traces, logs et signaux exploitables par des agents AIOps |

## Application hôte

La plateforme héberge une **micro-application** qui sert de cas d'usage de référence :
elle doit être déployée, mise à jour et supervisée par la plateforme elle-même, sans
intervention manuelle.

## Exigences

1. **Automatisation totale** — aucun déploiement réalisé à la main, ni pour
   l'infrastructure, ni pour l'application.
2. **Zero downtime** — toute mise à jour reste disponible pour les utilisateurs, avec
   vérification automatique de la santé avant et après bascule.
3. **Sécurité stricte** — moindre privilège, secrets maîtrisés, artefacts vérifiés,
   politiques appliquées et non contournables.

## Statut

Les phases 0 à 8 de [PLAN.md](PLAN.md) sont livrées. Chaque phase se termine par une preuve brute (sorties de commandes) rangée dans
[`docs/evidence/`](docs/evidence/).

| Phase | Ce qui fonctionne | Preuve |
|---|---|---|
| 0. Préparer | Décisions du plan notées, licence MIT de ce dépôt | [00-prepare.txt](docs/evidence/00-prepare.txt) |
| 1. Rapatrier les dépôts | k8s-aiops-agent et orders-gitops importés avec leur historique ; leurs tests tournent dans la CI de ce dépôt | [01-history-import.txt](docs/evidence/01-history-import.txt) |
| 2. Un seul cluster, un seul GitOps | Cluster kind à trois nœuds ; une application Argo CD racine déploie tout depuis Git ; Flux retiré | [02-single-gitops.txt](docs/evidence/02-single-gitops.txt) |
| 2b. orders-api, cible des incidents | Démos crash et fuite mémoire sur orders-api, diagnostiquées par l'agent AIOps | [02b-orders-api-failure-modes.txt](docs/evidence/02b-orders-api-failure-modes.txt) |
| 3. Gateway API | Envoy Gateway remplace ingress-nginx ; Argo Rollouts règle les poids du canary par une HTTPRoute ; promotion de v2 et retour arrière de v3 rejoués | [03-gateway-api.txt](docs/evidence/03-gateway-api.txt) |
| 4. Le canary et l'agent | L'alerte `OrdersApiRolloutAborted` déclenche l'agent, qui explique un canary annulé : métrique, valeur mesurée, seuil et commit | [04-canary-agent.txt](docs/evidence/04-canary-agent.txt) |
| 5. Sécurité | Images de l'agent signées (cosign sans clé) et refusées par Kyverno sans signature ; Pod Security Standards « restricted » sur `aiops` et `orders` ; Secrets scellés dans Git (Sealed Secrets) ; NetworkPolicy en refus par défaut, appliquées par kindnet | [05a-signed-images.txt](docs/evidence/05a-signed-images.txt), [05b-pod-security-network.txt](docs/evidence/05b-pod-security-network.txt) |
| 6. Observabilité | orders-api tracé sans changer son image (OpenTelemetry) ; traces dans Tempo, logs des pods dans Loki (gardés après suppression du pod), liés dans Grafana. Depuis l'alerte d'un canary en échec, l'agent trouve la trace d'une requête v3 en erreur et lit son log d'accès dans Loki ; le texte de l'analyse contient cette ligne, ajoutée par le code quand le LLM l'omet | [06a-telemetry-pipeline.txt](docs/evidence/06a-telemetry-pipeline.txt), [06b-agent-cites-loki.txt](docs/evidence/06b-agent-cites-loki.txt), [06c-analysis-quotes-loki.txt](docs/evidence/06c-analysis-quotes-loki.txt) |
| 7. Zéro downtime | Sous 50 requêtes/s, vider l'un ou l'autre worker et monter de v1 à v2 ne perd aucune requête (k6) ; avant les correctifs, vider le nœud d'Envoy en perdait 85 %. Envoy et Kyverno redondants, PodDisruptionBudget, arrêt progressif. Une v3 cassée ne touche que les 20 % de trafic du canary, pendant 85 s | [07-zero-downtime.txt](docs/evidence/07-zero-downtime.txt) |
| 8. Infrastructure as code | VPC et module EKS optionnel, désactivé par défaut ; en CI : `fmt`, `validate`, tflint, Trivy et un `terraform plan` contre un AWS simulé. Jamais appliqué sur AWS | [08-terraform.txt](docs/evidence/08-terraform.txt) |

Reste la phase 9 : la vitrine. Ce README sera alors réécrit en
anglais et en français, avec un schéma et une démo.

### Lancer la plateforme

Prérequis : Linux, podman sans root (ou docker), `make`, `curl` et un accès réseau
(Argo CD lit `main` sur GitHub, les images viennent de GHCR). L'amorçage s'arrête si
les limites inotify sont trop basses et affiche la commande `sysctl` à lancer une fois
avec root.

```bash
make setup   # installe kind et kubectl dans ~/.local/bin, sans root
NEW_KEY=1 make seal-secrets   # fork seulement : nouvelle clé de scellement, puis committer et pousser
make up      # cluster kind, Argo CD, puis tout le reste depuis Git
make ports   # URL d'accès (orders-api, Prometheus, Grafana, Argo CD)
make down    # détruit le cluster
```

Les Secrets sont chiffrés dans Git pour une seule clé, gardée hors du dépôt dans
`~/.config/production-grade-platform/sealed-secrets/`. Sans elle, `make up` s'arrête et
dit quoi faire : restaurer sa sauvegarde, ou (pour un fork) créer une nouvelle clé avec
`make seal-secrets`, committer, pousser, puis viser sa branche avec `GITOPS_REVISION`.
La clé privée n'a pas de phrase de passe : sauvegarder ce dossier chiffré (coffre de mots
de passe, archive `gpg -c`).

Au premier démarrage, Ollama télécharge son modèle : compter jusqu'à 20 minutes. La
mémoire est le risque principal ; voir « Risques et pièges connus » dans
[PLAN.md](PLAN.md).
