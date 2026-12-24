# Makefile — Point d'entrée unique de la plateforme.
#
# Le Makefile liste les actions possibles ; la logique vit dans bootstrap/*.sh
# et scripts/*.sh. Ce découpage a deux avantages :
#   - le Makefile reste lisible d'un coup d'œil (c'est le "menu" du projet) ;
#   - les scripts sont réutilisables tels quels, par un recruteur qui n'a pas
#     `make` installé, ou depuis un README.
#
# Usage : make help

SHELL := /bin/bash
.DEFAULT_GOAL := help

CLUSTER_NAME ?= platform
NAMESPACE    ?= aiops

.PHONY: help setup up down build demo demo-drain demo-crash demo-oom status apps logs ports \
        clean-images agent-logs agent-health test lint validate last-analysis \
        grafana-password argocd-password seal-secrets

## help : affiche cette aide
help:
	@echo ""
	@echo "  Production-Grade Developer Platform — cibles disponibles"
	@echo ""
	@grep -E '^## ' $(MAKEFILE_LIST) | sed 's/^## /  /' | awk -F' : ' '{printf "  \033[36m%-17s\033[0m %s\n", $$1, $$2}'
	@echo ""
	@echo "  Démarrage rapide :"
	@echo "    make setup        # installe kind + kubectl"
	@echo "    make up           # crée le cluster ; Argo CD déploie tout depuis Git"
	@echo "    make apps         # état des applications Argo CD"
	@echo "    make demo         # version cassée : retirée par le canary, expliquée par l'agent"
	@echo ""

## setup : installe kind et kubectl dans ~/.local/bin (sans root)
setup:
	@./bootstrap/setup.sh

## up : crée le cluster kind, installe Argo CD et lui confie le déploiement
# Argo CD suit main. Pour tester une branche poussée avant sa fusion :
#   make up GITOPS_REVISION=ma-branche
# make transmet la variable au script par l'environnement.
up:
	@./bootstrap/up.sh

## down : détruit le cluster et nettoie les ressources
down:
	@./bootstrap/down.sh

## build : construit les images (et les recharge si le cluster existe)
build:
	@./scripts/build-images.sh

## demo : une version cassée est contenue, retirée puis expliquée (5 min)
demo:
	@./scripts/demo-canary.sh

## demo-drain : vide un nœud sous charge, zéro requête perdue (3 min)
demo-drain:
	@./scripts/drain-test.sh $(CLUSTER_NAME)-worker

## demo-crash : fait crasher un pod d'orders-api (CrashLoopBackOff)
demo-crash:
	@./scripts/demo.sh crash

## demo-oom : fuite mémoire sur un pod d'orders-api jusqu'à l'OOMKill
demo-oom:
	@./scripts/demo.sh oom

## status : état des pods et services du cluster
status:
	@echo "--- Nodes ---"
	@kubectl get nodes
	@echo ""
	@echo "--- Pods (namespace $(NAMESPACE)) ---"
	@kubectl -n $(NAMESPACE) get pods -o wide
	@echo ""
	@echo "--- Services ---"
	@kubectl -n $(NAMESPACE) get svc

## apps : état des applications Argo CD (synchronisation et santé)
apps:
	@kubectl -n argocd get applications.argoproj.io

## argocd-password : mot de passe admin initial d'Argo CD (local uniquement)
argocd-password:
	@kubectl -n argocd get secret argocd-initial-admin-secret \
		-o jsonpath='{.data.password}' | base64 -d; echo

## logs : logs des pods d'orders-api
logs:
	@kubectl -n orders logs -l app=orders-api --tail=50 --prefix

## agent-logs : logs de l'agent IA (suivi en continu)
agent-logs:
	@kubectl -n $(NAMESPACE) logs -l app=aiops-agent -f --prefix

## agent-health : état de l'agent et de ses dépendances (Ollama, Prometheus)
# /health répond 503 quand une dépendance est en panne : c'est justement là
# qu'on veut lire le détail. http.client renvoie le corps quel que soit le
# code, là où urllib.urlopen lèverait une exception sans l'afficher.
agent-health:
	@kubectl -n $(NAMESPACE) exec deploy/aiops-agent -- \
		python3 -c "import http.client,sys; \
		c = http.client.HTTPConnection('localhost', 8080, timeout=10); \
		c.request('GET', '/health'); r = c.getresponse(); \
		print(r.status, r.read().decode()); sys.exit(r.status != 200)"

## last-analysis : dernier diagnostic de l'agent, formaté
last-analysis:
	@./scripts/last-analysis.sh

## seal-secrets : crée la clé de scellement si besoin et scelle les Secrets manquants
# NEW_KEY=1 pour une nouvelle clé (fork), RESEAL=1 pour changer les valeurs.
seal-secrets:
	@./scripts/seal-secrets.sh

## grafana-password : affiche le mot de passe admin Grafana (local uniquement)
# Le mot de passe vit dans un Secret, jamais dans Git. Cette cible existe pour
# que `make up` reste utilisable sans fouiller l'API Kubernetes.
grafana-password:
	@kubectl -n $(NAMESPACE) get secret aiops-grafana-admin \
		-o jsonpath='{.data.password}' | base64 -d; echo

## ports : affiche les URL d'accès aux services
ports:
	@echo "  orders-api  : curl -H 'Host: orders.local' http://localhost:8080/api/orders"
	@echo "  Prometheus  : http://localhost:30093"
	@echo "  Grafana     : http://localhost:30094  (admin / make grafana-password)"
	@echo "  Argo CD     : kubectl -n argocd port-forward svc/argocd-server 8081:443"
	@echo "                puis https://localhost:8081  (admin / make argocd-password)"
	@echo ""
	@echo "  L'agent IA n'est PAS exposé sur l'hôte : il est interne au cluster."
	@echo "  Pour l'atteindre :"
	@echo "    kubectl -n $(NAMESPACE) port-forward svc/aiops-agent 8080:8080"
	@echo "    puis http://localhost:8080/docs (documentation interactive)"
	@echo ""

## test : lance les tests unitaires de l'agent et de l'application (sans cluster)
test:
	@cd agent && python3 -m pytest -q
	@cd app && python3 -m pytest -q

## lint : vérifie le code Python (agent et application) avec ruff
# Lancé depuis agent/ : l'application n'a pas de configuration ruff propre,
# elle hérite donc de agent/pyproject.toml.
lint:
	@cd agent && python3 -m ruff check . ../app

## validate : vérifie scripts, Dockerfiles, Prometheus, Alertmanager, manifests et Terraform
validate:
	@./scripts/validate.sh

## clean-images : comme down, et supprime aussi les images du projet
clean-images:
	@./bootstrap/down.sh --images
