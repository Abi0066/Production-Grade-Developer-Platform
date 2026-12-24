# Production-Grade Developer Platform

[English version](README.md)

Une plateforme Kubernetes où une version cassée se retire toute seule, et où un agent IA explique pourquoi. Argo CD déploie tout depuis Git, et les résultats mesurés renvoient à des sorties de commandes brutes.

![make demo : une v3 cassée est publiée, limitée à 20 % du trafic, retirée, puis expliquée par l'agent](docs/media/demo.gif)

*Une vraie exécution de `make demo`, temps d'attente coupés. La sortie complète est dans [09-showcase.txt](docs/evidence/09-showcase.txt).*

## Résultats mesurés

| Ce qui se passe, sous 50 requêtes/s | Résultat |
|---|---|
| Montée de version de v1 à v2 | 0 requête perdue sur 16 500 |
| Drain de l'un ou l'autre worker | 0 requête perdue sur 13 501, contre 85 % avant les correctifs |
| Publication d'une v3 qui échoue à chaque requête | Retirée après 85 s ; seuls les 20 % de trafic du canary ont été exposés |

Méthode, sorties brutes et limites : [07-zero-downtime.txt](docs/evidence/07-zero-downtime.txt).

## Fonctionnement

```mermaid
flowchart TB
  dev[Commit] --> ci[CI : tests, Trivy, cosign]
  ci --> ghcr[(GHCR : images signées)]
  dev --> git[(Git : gitops/)]
  git --> argo[Argo CD]

  subgraph cluster[Cluster kind, 3 nœuds]
    argo --> kyverno{Kyverno : signée ?}
    kyverno --> rollout["Canary Argo Rollouts : 20, 50, 100 %"]
    users[Utilisateurs] --> envoy[Envoy Gateway]
    envoy -->|poids réglés par le canary| rollout
    rollout --> prom[Prometheus]
    envoy --> obs[Loki et Tempo]
    prom -->|"taux de succès sous 95 % : retrait"| rollout
    prom -->|alerte| agent[Agent AIOps]
    obs --> agent
    agent --> llm[Ollama, LLM local]
  end

  ghcr --> kyverno
```

1. **Publication.** Argo CD applique ce que dit Git et annule les changements manuels.
2. **Canary.** Argo Rollouts envoie 20 % du trafic à la nouvelle version et mesure son taux de succès dans Prometheus. Trois mauvaises mesures la retirent.
3. **Explication.** L'alerte arrive à l'agent. Son code décide du verdict : métrique, valeur mesurée, seuil, commit. Il retrouve ensuite une requête en échec dans Tempo et sa ligne de log dans Loki. Le LLM ne fait que rédiger.

Ce partage est la règle de conception principale : **le code décide, le LLM explique.** Le modèle ne peut déclencher aucune action, et la preuve reste dans le rapport même quand il l'oublie.

## Essayer

Il faut Linux, Podman sans root (ou Docker), `git`, `make`, `jq`, `curl`, `openssl` et `python3`. Testé sur Fedora avec Podman et 30 Go de RAM. Rien à forker, aucun compte, aucun secret à fournir.

```bash
git clone https://github.com/Abi0066/Production-Grade-Developer-Platform.git
cd Production-Grade-Developer-Platform
make setup   # installe kind et kubectl dans ~/.local/bin, sans root
make up      # crée le cluster, puis Argo CD déploie tout depuis Git
make demo    # l'histoire ci-dessus, environ 4 minutes
```

`~/.local/bin` doit être dans votre `PATH`. Le premier `make up` télécharge les images et le LLM : compter jusqu'à 25 minutes. Si les limites inotify sont trop basses, il s'arrête et affiche les commandes à lancer avec root.

| Commande | Effet |
|---|---|
| `make demo-drain` | Vide un worker sous charge et compte les requêtes perdues |
| `make demo-oom` | Fait fuir la mémoire d'un pod jusqu'à ce que Kubernetes le tue ; l'agent pose le diagnostic |
| `make apps`, `make ports` | État des applications Argo CD, URL d'accès |
| `make validate` | Vérifie scripts, manifests, règles d'alerte et Terraform, dans des conteneurs |
| `make down` | Supprime le cluster |

## Contenu

| Domaine | Outils | Preuve |
|---|---|---|
| GitOps | Argo CD, une seule application racine | [02](docs/evidence/02-single-gitops.txt) |
| Livraison progressive | Argo Rollouts, Gateway API, Envoy Gateway | [03](docs/evidence/03-gateway-api.txt) |
| AIOps | Agent Python, Ollama, verdicts déterministes | [04](docs/evidence/04-canary-agent.txt), [06c](docs/evidence/06c-analysis-quotes-loki.txt) |
| Chaîne d'approvisionnement | Trivy, signatures cosign sans clé, SBOM ; Kyverno refuse les images de l'agent non signées | [05a](docs/evidence/05a-signed-images.txt) |
| Sécurité à l'exécution | Pods « restricted », réseau refusé par défaut, Sealed Secrets | [05b](docs/evidence/05b-pod-security-network.txt) |
| Observabilité | OpenTelemetry, Prometheus, Loki, Tempo, Grafana | [06a](docs/evidence/06a-telemetry-pipeline.txt), [06b](docs/evidence/06b-agent-cites-loki.txt) |
| Zéro downtime | Passerelle et admission redondantes, PodDisruptionBudget, k6 | [07](docs/evidence/07-zero-downtime.txt) |
| Infrastructure as code | VPC et module EKS optionnel en Terraform, plan testé contre un AWS simulé | [08](docs/evidence/08-terraform.txt) |

## Pièges résolus

- **Une analyse qui jugeait saine une version morte.** Entourer toute la requête Prometheus d'un `or vector(1)` protège le démarrage à froid. Mais quand toutes les requêtes échouent, il n'y a aucune série 2xx : le ratio est vide et le repli répond 100 %. Le nombre de succès retombe maintenant à 0 avant la division.
- **Un contrôle de sécurité qui causait la panne.** Kyverno refuse tout pod quand il ne peut pas répondre. Kyverno et la passerelle n'avaient qu'un réplica chacun, sur le nœud vidé : la passerelle s'arrêtait, et rien ne pouvait la relancer ailleurs. 85 % des requêtes étaient perdues. Le refus reste, car il bloque les images non signées. Ce sont eux deux qui sont devenus redondants.
- **Des requêtes perdues par un arrêt propre.** Un pod en cours d'arrêt fermait son port avant qu'Envoy ne sache qu'il partait. Une pause `preStop` de 10 secondes laisse à Envoy le temps de l'apprendre.
- **Des contrôles qui réussissaient sans rien contrôler.** Trivy ne trouvait rien dans le module EKS parce que le module était désactivé, et un test de montée de version pouvait réussir sans rien déployer. Les deux échouent maintenant quand il le faut.
- **Un LLM qui oublie la preuve.** Le modèle local omettait la ligne de log qu'on lui demandait de citer. Le code l'ajoute désormais.

## Limites

- Tout tourne sur une seule machine, avec un seul control-plane. Les drains sont testés, pas la perte brutale d'un nœud.
- Le module EKS n'a jamais été appliqué. Son plan est vérifié contre un AWS simulé, qui ignore les quotas, les droits IAM et ce qui est disponible dans la région.
- Sur un CPU, le LLM local met environ une minute.
- Les Secrets du dépôt sont scellés pour le cluster du propriétaire. Un clone neuf en reçoit d'aléatoires, générés dans son propre cluster.

## Dépôt

`gitops/` contient l'état désiré, `agent/` l'agent AIOps, `terraform/` la partie AWS, `bootstrap/` le seul geste manuel, `scripts/` les démos et les tests, `docs/evidence/` les preuves. L'application de démo est dans [orders-api](https://github.com/Abi0066/orders-api). Historique, en anglais : [CHANGELOG.md](CHANGELOG.md). Plan et décisions : [PLAN.md](PLAN.md).

Pour faire tourner votre fork, remplacez l'URL du dépôt dans `gitops/`, puis créez votre clé de scellement avec `NEW_KEY=1 make seal-secrets` (demande `kubeseal`), committez et poussez. Si un cluster tourne déjà sans clé, lancez d'abord `make down`. Sauvegardez `~/.config/production-grade-platform/sealed-secrets/` : sans cette clé, les Secrets de Git ne se déchiffrent plus.

Licence : [MIT](LICENSE)
