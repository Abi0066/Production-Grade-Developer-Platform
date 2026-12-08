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

Les phases 0 à 4 de [PLAN.md](PLAN.md) sont livrées ; la phase 5 (sécurité) est en
cours. Chaque phase se termine par une preuve brute (sorties de commandes) rangée dans
[`docs/evidence/`](docs/evidence/).

| Phase | Ce qui fonctionne | Preuve |
|---|---|---|
| 0. Préparer | Décisions du plan notées, licence MIT de ce dépôt | [00-prepare.txt](docs/evidence/00-prepare.txt) |
| 1. Rapatrier les dépôts | k8s-aiops-agent et orders-gitops importés avec leur historique ; leurs tests tournent dans la CI de ce dépôt | [01-history-import.txt](docs/evidence/01-history-import.txt) |
| 2. Un seul cluster, un seul GitOps | Cluster kind à trois nœuds ; une application Argo CD racine déploie tout depuis Git ; Flux retiré | [02-single-gitops.txt](docs/evidence/02-single-gitops.txt) |
| 2b. orders-api, cible des incidents | Démos crash et fuite mémoire sur orders-api, diagnostiquées par l'agent AIOps | [02b-orders-api-failure-modes.txt](docs/evidence/02b-orders-api-failure-modes.txt) |
| 3. Gateway API | Envoy Gateway remplace ingress-nginx ; Argo Rollouts règle les poids du canary par une HTTPRoute ; promotion de v2 et retour arrière de v3 rejoués | [03-gateway-api.txt](docs/evidence/03-gateway-api.txt) |
| 4. Le canary et l'agent | L'alerte `OrdersApiRolloutAborted` déclenche l'agent, qui explique un canary annulé : métrique, valeur mesurée, seuil et commit | [04-canary-agent.txt](docs/evidence/04-canary-agent.txt) |
| 5. Sécurité (en cours) | La CI signe désormais les images de l'agent (cosign sans clé), avec SBOM et provenance ; l'image déployée sur `main` n'est pas encore signée. À venir : refus des images non signées par Kyverno, Pod Security Standards « restricted », Sealed Secrets, Cilium et NetworkPolicy | à venir |

Restent les phases 6 à 9 : observabilité (OpenTelemetry, Loki, Tempo), zero downtime
prouvé par k6, Terraform vérifié en CI, puis la vitrine. Ce README sera alors réécrit en
anglais et en français, avec un schéma et une démo.

### Lancer la plateforme

Prérequis : Linux, podman sans root (ou docker), `make`, `curl` et un accès réseau
(Argo CD lit `main` sur GitHub, les images viennent de GHCR). L'amorçage s'arrête si
les limites inotify sont trop basses et affiche la commande `sysctl` à lancer une fois
avec root.

```bash
make setup   # installe kind et kubectl dans ~/.local/bin, sans root
make up      # cluster kind, Argo CD, puis tout le reste depuis Git
make ports   # URL d'accès (orders-api, Prometheus, Grafana, Argo CD)
make down    # détruit le cluster
```

Au premier démarrage, Ollama télécharge son modèle : compter jusqu'à 20 minutes. La
mémoire est le risque principal ; voir « Risques et pièges connus » dans
[PLAN.md](PLAN.md).
