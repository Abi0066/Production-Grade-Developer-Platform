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

Projet en construction. Ce dépôt documente l'objectif et le périmètre ; l'implémentation
de la plateforme reste à réaliser.
