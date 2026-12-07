# Production-Grade Developer Platform — règles du projet

Lis `PLAN.md` au début de chaque session : c'est la référence du projet.

## Avant tout

- Si la colonne « Ton choix » du tableau des décisions de `PLAN.md` est vide,
  ne commence pas la phase 0 : demande-moi de la remplir.
- Une phase à la fois, dans l'ordre de `PLAN.md`. Avant d'écrire du code pour
  une phase, propose son plan détaillé et attends mon accord.

## Façon de travailler

- Une phase = une branche (`phase-N-<sujet>`) + une pull request. Jamais de
  commit direct sur `main`.
- Petits commits, un sujet par commit. Je relis chaque pull request.
- Chaque phase se termine par une preuve dans `docs/evidence/` (sortie de
  commande, capture, rapport), comme dans orders-gitops.
- La CI doit être verte avant de demander une relecture.

## Règles techniques

- Le code déterministe décide, le LLM explique (principe de l'agent
  k8s-aiops-agent) : ne jamais confier à l'IA une décision qu'un `if` peut prendre.
- Tout ce qui tourne dans le cluster passe par Git et Argo CD ; le seul geste
  manuel est le script d'amorçage.
- Images référencées par tag `sha-…` immuable, jamais `latest`.
- Pods durcis : non-root, système de fichiers en lecture seule, capacités retirées.
- Les dépôts sources (k8s-aiops-agent, orders-gitops, orders-api) sont lus,
  jamais modifiés depuis ce projet, sauf demande explicite de ma part.

## Ce qu'il ne faut jamais faire

- `terraform apply` sans mon accord explicite : ça coûte de l'argent.
- Mettre un secret en clair dans Git (mots de passe, jetons, clés).
- Désactiver Trivy, Kyverno ou un test pour faire passer la CI.
- Supprimer l'historique des dépôts sources.

## Environnement

Fedora, Podman sans root, kind. Les limites inotify et la RAM sont les pièges
connus : voir « Risques et pièges connus » dans `PLAN.md`.
