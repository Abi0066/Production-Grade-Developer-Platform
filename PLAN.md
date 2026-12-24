# Plan de fusion : Production-Grade Developer Platform

Plan rédigé le 4 décembre 2026. Version vivante, avec le schéma : https://claude.ai/artifact/JSYi8yXYWKsDiFvbEXqZhb

> **Décisions prises le 7 décembre 2026 :** toutes les recommandations du tableau des décisions sont acceptées (« OK »).

## En bref

Production-Grade-Developer-Platform devient le dépôt de la plateforme : il absorbe k8s-aiops-agent et orders-gitops, avec leur historique de commits. orders-api reste un dépôt à part, celui de l'application. Le travail se fait en dix phases, de la préparation à la vitrine finale.

- **Pourquoi garder orders-api à part.** Séparer le code de l'application de l'état désiré du cluster, c'est la pratique GitOps standard. La plateforme référence ses images par tag `sha-…`, déjà scannées et signées.
- **Une phase = une branche + une pull request.** Tu relis chaque pull request avant fusion, et la CI doit être verte. Rien n'est écrit directement sur `main`.
- **Chaque phase se termine par une preuve.** Une sortie de commande ou une capture rangée dans `docs/evidence/`, comme dans orders-gitops.

Dépôts sources :

- https://github.com/Abi0066/k8s-aiops-agent (agent de diagnostic, Prometheus, Flux)
- https://github.com/Abi0066/orders-gitops (canary Argo Rollouts, Argo CD)
- https://github.com/Abi0066/orders-api (application ; reste à part)

## État des lieux

Quatre des six domaines du README sont déjà couverts par les trois dépôts. Les vrais manques sont l'admission des images, les secrets, les traces et logs, la preuve du zéro downtime et l'infrastructure réellement appliquée.

| Domaine du README | Ce qui existe déjà | Où | Ce qui manque |
| --- | --- | --- | --- |
| GitOps | Argo CD en sync automatique, et aussi Flux | orders-gitops, k8s-aiops-agent | Choisir un seul outil |
| Progressive delivery | Canary Argo Rollouts, poids réels via ingress-nginx (remplacé par Gateway API en phase 3), analyse Prometheus, retour arrière automatique | orders-gitops | Remplacer ingress-nginx, qui n'a plus de correctifs de sécurité depuis mars 2026 |
| Kubernetes | Cluster kind à un nœud, Podman sans root | les deux | Plusieurs nœuds, pour tester un drain et les PodDisruptionBudget |
| Infrastructure as code | Module VPC Terraform, jamais appliqué | k8s-aiops-agent | Un `terraform plan` vérifié en CI, et un EKS optionnel |
| DevSecOps | Trivy bloquant, signature cosign sans clé, SBOM et provenance, pods durcis | orders-api, k8s-aiops-agent | Refuser les images non signées à l'admission ; signer l'image de l'agent ; gérer les secrets ; NetworkPolicy réellement appliquées |
| Observabilité AIOps | Prometheus, Alertmanager, Grafana, agent de diagnostic avec IA locale | k8s-aiops-agent | Traces et logs ; relier l'agent aux échecs de canary |

Sources : annonce de fin d'ingress-nginx (https://kubernetes.io/blog/2025/11/11/ingress-Nginx-retirement/), sections « Limites connues » et « Not done yet » des README.

## Architecture cible

```text
Commit dans orders-api
  -> CI : tests, Trivy, signature cosign, SBOM
  -> Image signée sur GHCR
  -> Commit de release dans la plateforme (tag sha épinglé)
  -> Argo CD synchronise
  -> Kyverno : image signée ?
       non -> image refusée, rien ne démarre
       oui -> Canary à 20 % via Gateway API
              -> Analyse Prometheus : succès >= 95 % ?
                   oui -> Promotion à 100 %
                          -> (plus tard) incident en exécution -> Alertmanager
                   non -> Retour arrière automatique -> Alertmanager
                                                        -> Agent IA : verdict et explication
```

Une image non signée n'atteint jamais le cluster. Un canary sous 95 % de succès est retiré, puis l'agent explique pourquoi ; le même agent traite les incidents qui surviennent après la promotion. Ingress-nginx est remplacé par Gateway API, avec le plugin officiel d'Argo Rollouts (https://rollouts-plugin-trafficrouter-gatewayapi.readthedocs.io/en/latest/quick-start/).

## Structure du dépôt

Tout ce qui tourne dans le cluster vit sous `gitops/` et passe par Argo CD ; le seul geste manuel est le script d'amorçage.

```text
Production-Grade-Developer-Platform/
├── README.md                vitrine : schéma, démo, pièges résolus
├── Makefile                 make up, make demo, make down
├── cluster/kind-config.yaml 1 control-plane + 2 workers, ports fusionnés
├── bootstrap/               amorçage : kind + Argo CD + app of apps
├── gitops/
│   ├── root-app.yaml        l'application Argo CD qui déploie tout le reste
│   ├── platform/            Envoy Gateway, Argo Rollouts, Kyverno, Sealed Secrets
│   ├── observability/       Prometheus, Alertmanager, Grafana, Loki, Tempo, OTel
│   ├── aiops/               agent IA + Ollama
│   └── apps/orders-api/     Rollout, AnalysisTemplate, HTTPRoute, loadgen
├── agent/                   code Python de l'agent et ses tests
├── policies/                politiques Kyverno et leurs tests
├── terraform/               VPC + EKS optionnel, plan vérifié en CI
├── tests/
│   ├── k6/                  test de charge « zéro downtime »
│   └── promql/              règles d'alerte et requêtes d'analyse
├── docs/evidence/           une preuve par phase
└── .github/workflows/       CI agent, CI infra, images signées
```

L'application de démo de k8s-aiops-agent (`app/`) disparaît : orders-api la remplace, à condition de lui ajouter ses modes de panne (crash, fuite mémoire).

## Les phases

Dix phases, dans un ordre où chacune laisse une plateforme qui fonctionne. Les phases 5 et 6 sont indépendantes et peuvent s'inverser.

0. **Préparer**
   - À faire : remplir les décisions ci-dessous, ajouter une licence MIT à orders-gitops et orders-api, créer la branche de travail.
   - Fini quand : les décisions sont notées dans ce fichier et la branche de travail existe.
1. **Rapatrier les dépôts avec leur historique**
   - À faire : réécrire k8s-aiops-agent et orders-gitops dans des sous-dossiers (`git filter-repo --to-subdirectory-filter`), puis les fusionner ici. Adapter les workflows de CI aux nouveaux chemins.
   - Fini quand : les tests de l'agent et les tests des règles d'alerte passent dans la CI de ce dépôt, et `git log` montre les commits d'origine.
2. **Un seul cluster, un seul GitOps**
   - À faire : une application Argo CD racine qui déploie tout ; retirer Flux ; adapter la règle de l'agent qui détecte le label `kustomize.toolkit.fluxcd.io/name`, pour qu'elle reconnaisse l'annotation de suivi d'Argo CD. Un cluster kind à trois nœuds avec les ports fusionnés.
   - À faire aussi : garder le Prometheus écrit à la main, dont les règles sont testées, et y ajouter la découverte des pods dont l'analyse canary a besoin pour lire `rollouts_pod_template_hash`. Dans orders-api, ajouter les modes crash et fuite mémoire.
   - Fini quand : depuis un cluster supprimé, `make up` donne toutes les applications Argo CD « Synced » et « Healthy », et la démo OOMKill donne toujours le bon diagnostic.
3. **Remplacer ingress-nginx par Gateway API**
   - À faire : installer Envoy Gateway et le plugin Gateway API d'Argo Rollouts, puis passer les poids du canary par une HTTPRoute.
   - Fini quand : la promotion de v2 et le retour arrière de v3 se rejouent à l'identique, avec de nouvelles preuves.
4. **Le pont entre le canary et l'agent**
   - À faire : une règle d'alerte sur l'abandon d'un rollout ; un nouveau verdict déterministe dans `diagnosis.py`, qui lit l'AnalysisRun (métrique en échec, valeur mesurée, seuil) et le commit synchronisé par Argo CD. Aucune correction automatique : Argo Rollouts a déjà annulé. Le LLM rédige l'explication, et le verdict est couvert par des tests unitaires.
   - Fini quand : déployer v3 avec `FAIL_RATE=100` produit une analyse qui cite le taux mesuré, le seuil de 95 % et le commit, rangée dans les preuves.
5. **Une sécurité non contournable**
   - À faire : reprendre la signature cosign, le SBOM et la provenance d'orders-api pour les images de l'agent ; une politique Kyverno qui refuse toute image `ghcr.io/abi0066/*` non signée par les workflows du projet ; le niveau « restricted » des Pod Security Standards ; Sealed Secrets à la place de `ensure-secrets.sh` ; des NetworkPolicy qui s'appliquent vraiment.
   - Écart (2026-12-09) : pas de Cilium. kindnet, le CNI par défaut de kind, applique déjà les NetworkPolicy (vérifié : un deny-all coupe un flux qui passait juste avant). On évite le risque de Cilium sur Podman sans root et on garde la mémoire pour la plateforme.
   - Fini quand : trois preuves existent. Une image non signée est refusée, un flux interdit est bloqué, et un scan de secrets en CI ne trouve rien en clair.
6. **Une observabilité complète**
   - À faire : instrumenter orders-api avec OpenTelemetry, ajouter un OTel Collector, Loki pour les logs et Tempo pour les traces, reliés dans Grafana. L'agent lit désormais les logs dans Loki, qui survivent au redémarrage du pod.
   - Fini quand : depuis une alerte, on ouvre la trace d'une requête en erreur et ses logs, et l'analyse de l'agent cite une ligne venue de Loki.
   - Écarts (2026-12-10) :
     - orders-api est instrumenté sans toucher à son dépôt ni à son image. Un init container copie l'auto-instrumentation Node.js officielle d'OpenTelemetry, chargée par `NODE_OPTIONS`, sans OpenTelemetry Operator.
     - Le collecteur qui lit `/var/log/pods` monte un hostPath. Son namespace `otel-agent` est donc la seule exception au niveau « restricted » : enforce privileged, audit restricted.
     - Trois PR, parce que Kyverno n'admet que l'image de l'agent signée sur main : le code d'abord, puis l'image épinglée et ses preuves.
     - La ligne de Loki est ajoutée au texte par le code quand le LLM l'omet, ce qui est le cas dans la preuve 06c.
7. **Le zéro downtime prouvé**
   - À faire : un test de charge k6 à débit constant pendant une montée de version saine et pendant le drain d'un nœud ; ajouter un PodDisruptionBudget et répartir les pods sur les nœuds.
   - Fini quand : le rapport k6 montre zéro requête en échec pendant la montée de v2 et pendant le drain. Pour v3, il mesure la part d'erreurs que le canary a laissé passer.
   - Écart (2026-12-24) : un PodDisruptionBudget sur orders-api ne suffisait pas. Envoy et l'admission de Kyverno, en réplica unique, coupaient le service pendant un drain ; ils passent à deux réplicas. Le webhook de Kyverno reste en `failurePolicy: Fail`.
8. **L'infrastructure as code vérifiée**
   - À faire : `terraform fmt`, `validate`, tflint et un scan de configuration en CI, puis un module EKS optionnel à côté du VPC. Aucun `apply` sans accord explicite, car il coûte de l'argent.
   - Fini quand : le `terraform plan` passe en CI ; si le coût est accepté, la même démo tourne sur EKS puis tout est détruit.
   - Écart (2026-12-24) : le plan de la CI est fait contre un AWS simulé (`terraform test`, `mock_provider`), sans compte ni identifiants. Un plan réel et la démo sur EKS attendent un accord sur le coût.
9. **La vitrine**
   - À faire : un README unique avec le schéma, un GIF de démo et tous les « pièges résolus » réunis ; un CHANGELOG ; le lien de chaque ancien dépôt vers la plateforme.
   - Fini quand : un clone neuf suffit à lancer `make up` puis `make demo`, en suivant seulement le README.
   - Écart (2026-12-24) : `make demo` ne pousse rien. Argo CD suit un commit de la branche publique `demo/broken-release`, jamais fusionnée, puis revient : un visiteur n'a pas de droit d'écriture. Sans la clé de scellement, `make up` crée des Secrets aléatoires dans le cluster. Les liens depuis les anciens dépôts restent à ajouter, avec accord.

## Décisions à prendre avant de commencer

Sept choix bloquent la phase 0. Écris ton choix dans la dernière colonne (« OK » pour suivre la recommandation).

| Décision | Recommandation | Pourquoi | Ton choix |
| --- | --- | --- | --- |
| Argo CD ou Flux | Argo CD | Il va de pair avec Argo Rollouts, et son interface se montre bien en entretien | OK |
| orders-api à part ou dans la plateforme | À part | Séparer code et état désiré est la pratique GitOps standard | OK |
| Garder l'historique des commits | Oui | Il montre ta progression, et la réécriture en sous-dossiers évite les conflits | OK |
| Une ou deux applications de démo | Une seule, orders-api enrichie | Une démo plus simple à raconter, et moins de mémoire | OK |
| Langue du README | Anglais, avec une version française | Comme k8s-aiops-agent ; la plateforme vise un public international | OK |
| Où tourne le modèle d'IA | Ollama hors du cluster, ou un modèle 7B | Le 14B réclame environ 12 Go de RAM libre à lui seul | OK, précisé en phase 2 : Ollama dans le cluster avec `qwen2.5-coder:7b` (un pod kind ne joint pas un Ollama qui écoute sur le 127.0.0.1 de l'hôte) |
| EKS réel | Seulement le `plan` pour l'instant | Un `apply` coûte de l'argent ; on décidera après la phase 7 | OK |

## Risques et pièges connus

Le risque principal est la mémoire de la machine : la plateforme complète additionne tout ce que les deux clusters faisaient séparément, plus Loki, Tempo et Kyverno.

| Risque | Ce qui peut arriver | Parade |
| --- | --- | --- |
| Mémoire insuffisante | Le cluster rame ou des pods sont tués par manque de mémoire | Sortir Ollama du cluster ou prendre un modèle plus léger ; mesurer la RAM à chaque phase |
| Limites inotify | Avec trois nœuds, containerd et le repo-server d'Argo CD épuisent les instances, comme les deux README le signalent déjà | Relever `fs.inotify.max_user_instances` et `max_user_watches` dans le script d'amorçage |
| Cilium sur kind avec Podman sans root | L'installation résiste ou le réseau des pods casse | Levé en phase 5 : Cilium écarté, kindnet applique les NetworkPolicy |
| Kyverno trop strict | Il bloque Ollama, Grafana ou ses propres pods | Viser seulement `ghcr.io/abi0066/*`, et passer en mode « Audit » avant « Enforce » |
| Plugin Gateway API d'Argo Rollouts | Une version moins mûre que l'intégration ingress-nginx | Levé en phase 3 : plugin v0.18.0 vérifié par SHA-256, promotion et retour arrière rejoués (`docs/evidence/03-gateway-api.txt`) ; ingress-nginx retiré |
| Logique Flux dans l'agent | Les tests de `test_remediation.py` cassent à la phase 2 | Réécrire ces tests en même temps que la règle |
| Fusion des historiques | Conflits sur les fichiers présents à la racine des deux dépôts | Réécrire chaque dépôt dans son sous-dossier avant la fusion |
| Limite de 2048 tâches par nœud kind (podman, `pids_limit`) | nginx ne peut plus créer de threads (probablement au reload, pic non mesuré) : des workers meurent sans relance et une partie des connexions à l'ingress reste sans réponse (vu en phase 2b) | Phase 2b : `worker-processes: "2"` dans le ConfigMap d'ingress-nginx ; phase 3 : `concurrency: 2` dans l'EnvoyProxy de la passerelle ; si d'autres pods butent sur la limite, relever `pids_limit` dans `~/.config/containers/containers.conf` [À VÉRIFIER], puis recréer le cluster |
