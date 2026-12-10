"""L'agent IA : service web qui reçoit les alertes et les diagnostique.

Flux général
------------

    Alertmanager ──POST /webhook──▶ cet agent
                                        │
                        ┌───────────────┴───────────────┐
                        │  réponse HTTP 200 immédiate  │  ← BackgroundTask
                        └───────────────┬───────────────┘
                                        │
                            ┌───────────▼───────────┐
                            │  pour chaque alerte   │
                            │    "firing"           │
                            └───────────┬───────────┘
                                        │
              ┌─────────────────────────┼─────────────────────────┐
              ▼                         ▼                         ▼
        API Kubernetes             Prometheus              Ollama
     (pod, logs, events)     (redémarrages, exit code)   /api/chat
                                        │
                                        ▼
                            verdict déterministe (code)
                                        │
                                        ▼
                    action corrective, décidée par le code
                     (OOMKilled certain : limite mémoire relevée)
                                        │
                                        ▼
                            cause racine en 3 phrases,
                                    loggée
"""

from __future__ import annotations

import asyncio
import hmac
import json
import logging
import os
import time
from contextlib import asynccontextmanager
from datetime import datetime, timezone
from typing import Any, Dict, List

import httpx
from fastapi import BackgroundTasks, FastAPI, Request, status
from fastapi.responses import JSONResponse

from .collector import (
    Evidence,
    build_k8s_client,
    collect_events,
    collect_logs,
    collect_metrics,
    extract_last_termination,
    find_target_pod,
    summarize_pod_status,
)
from .canary import collect_canary, diagnose_canary, format_canary_constraint
from .telemetry import (
    attach_citation,
    choose_citation,
    collect_error_traces,
    collect_pod_logs_from_loki,
    format_citation_for_prompt,
    format_traces_for_prompt,
)
from .diagnosis import diagnose, format_verdict_for_prompt
from .llm import call_ollama, check_ollama_health
from .models import Alert, AlertGroup
from .remediation import (
    AutohealConfig,
    build_apps_client,
    build_custom_objects_client,
    format_remediation_for_prompt,
    remediate,
)

# ---------------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------------
# Tout est lu dans les variables d'environnement : c'est la convention
# Kubernetes (12-factor). Les valeurs par défaut correspondent au
# déploiement local de ce projet.

# L'adresse d'Ollama. Dans le cluster, on utilise le nom DNS interne du
# Service Kubernetes — pas une IP en dur, pour que le pod soit reconfigurable
# et que le Service fasse le load-balancing.
OLLAMA_URL = os.environ.get("OLLAMA_URL", "http://ollama.aiops.svc.cluster.local:11434")

# L'adresse de Prometheus. Idem : nom DNS interne du Service.
PROMETHEUS_URL = os.environ.get("PROMETHEUS_URL", "http://prometheus.aiops.svc.cluster.local:9090")

# Phase 6 : logs (Loki) et traces (Tempo). GRAFANA_URL sert seulement à
# construire les liens du rapport : c'est l'adresse vue depuis l'hôte.
LOKI_URL = os.environ.get("LOKI_URL", "http://loki.aiops.svc.cluster.local:3100")
TEMPO_URL = os.environ.get("TEMPO_URL", "http://tempo.aiops.svc.cluster.local:3200")
GRAFANA_URL = os.environ.get("GRAFANA_URL", "http://localhost:30094")

# Alertes sur des requêtes en échec : l'agent y joint les traces en erreur
# du service (Tempo) et le log d'accès de la première (Loki). Le service
# vient du label `component` de l'alerte, ou `rollout` pour un canary.
ERROR_TRACE_ALERTS = {"OrdersApiHighErrorRate", "OrdersApiRolloutAborted"}

# Le modèle utilisé. Doit correspondre à un modèle téléchargé dans Ollama.
OLLAMA_MODEL = os.environ.get("OLLAMA_MODEL", "qwen2.5-coder:14b")

# Le namespace Kubernetes que l'agent surveille.
WATCHED_NAMESPACE = os.environ.get("WATCHED_NAMESPACE", "aiops")

# Timeout de l'appel au LLM. Long : un modèle de 14 milliards de paramètres
# sur CPU met plusieurs dizaines de secondes à répondre, davantage au premier
# appel (chargement du modèle en mémoire).
LLM_TIMEOUT = float(os.environ.get("LLM_TIMEOUT", "300"))

# Fenêtre d'anti-doublon, en secondes. Alertmanager renvoie TOUT le groupe
# dès qu'une alerte y entre ou en sort (group_interval) : sans ce garde-fou,
# une alerte déjà diagnostiquée repartirait pour 30 à 90 s d'inférence.
DEDUP_WINDOW_S = float(os.environ.get("DEDUP_WINDOW_S", "600"))

# Jeton partagé attendu dans l'en-tête `Authorization: Bearer ...`.
#
# Vide = webhook non configuré : on REFUSE les requêtes (503) au lieu
# d'accepter n'importe qui. Un webhook ouvert est un chemin d'écriture : un
# pod compromis pourrait forger une alerte, et l'agent a le droit de patcher
# un Deployment. Le Secret vient d'un SealedSecret (scripts/seal-secrets.sh) ; il
# est monté en `optional: true`, donc le pod démarre même sans lui et
# répond 503 avec un message explicite.
WEBHOOK_TOKEN = os.environ.get("WEBHOOK_TOKEN", "")

# Auto-guérison (étape 4) : désactivée et en dry-run par défaut. Lue ici,
# au chargement du module : une valeur invalide (facteur <= 1, plafond
# illisible) fait échouer le démarrage du pod au lieu du premier incident.
# Détail des garde-fous dans le module `remediation`.
AUTOHEAL = AutohealConfig.from_env()

# ---------------------------------------------------------------------------
# Logging
# ---------------------------------------------------------------------------
# On configure le logging explicitement : par défaut, uvicorn ne montre que
# ses propres logs, pas ceux de l'application.
logging.basicConfig(
    level=os.environ.get("LOG_LEVEL", "INFO"),
    format="%(asctime)s %(levelname)-8s [%(name)s] %(message)s",
)
log = logging.getLogger("aiops-agent")

# ---------------------------------------------------------------------------
# Cycle de vie
# ---------------------------------------------------------------------------
# Les clients sont créés au démarrage (lifespan) et partagés : les recréer
# à chaque requête serait coûteux (nouvelle connexion TLS à chaque fois).
core_v1 = None
apps_v1 = None
custom_objects = None
http_client: httpx.AsyncClient | None = None

# Empreintes des alertes récemment prises en charge -> instant (monotonic).
# Un simple dict suffit : l'agent tourne avec un seul processus uvicorn.
_recent_alerts: Dict[str, float] = {}


@asynccontextmanager
async def lifespan(_app: FastAPI):
    """Initialise les clients au démarrage du pod, les ferme à l'arrêt.

    Le code avant `yield` est exécuté par uvicorn juste avant d'accepter
    les requêtes. C'est le bon moment pour créer la connexion HTTP et le
    client Kubernetes : s'ils échouent ici, le pod ne passe pas Ready et
    Kubernetes ne route pas de trafic vers lui — c'est le comportement
    souhaité. Le code après `yield` s'exécute à l'arrêt du pod.

    `lifespan` remplace `@app.on_event("startup"/"shutdown")`, déprécié
    par FastAPI.
    """
    global core_v1, apps_v1, custom_objects, http_client

    log.info("Démarrage de l'agent IA")
    log.info("  Ollama     : %s (modèle : %s)", OLLAMA_URL, OLLAMA_MODEL)
    log.info("  Prometheus : %s", PROMETHEUS_URL)
    log.info("  Loki       : %s", LOKI_URL)
    log.info("  Tempo      : %s", TEMPO_URL)
    log.info("  Namespace  : %s", WATCHED_NAMESPACE)
    log.info("  Auto-guérison : %s", AUTOHEAL.describe())

    core_v1 = await build_k8s_client()
    apps_v1 = build_apps_client(core_v1)
    custom_objects = build_custom_objects_client(core_v1)

    # timeout=None pour httpx : le timeout par défaut (5 s) est trop court
    # pour l'appel au LLM, qui peut prendre une minute. On gère donc les
    # timeouts explicitement, requête par requête.
    http_client = httpx.AsyncClient(timeout=None)

    # Vérification de la connectivité au démarrage : on veut savoir
    # immédiatement si Ollama est injoignable, plutôt que de le découvrir
    # au premier incident.
    health = await check_ollama_health(http_client, OLLAMA_URL)
    if health["ok"]:
        log.info("Ollama joignable. Modèles : %s", health["models"])
        if OLLAMA_MODEL not in health["models"]:
            log.warning(
                "Le modèle %s n'est PAS dans la liste des modèles "
                "disponibles : %s",
                OLLAMA_MODEL,
                health["models"],
            )
    else:
        log.warning("Ollama injoignable au démarrage : %s", health["error"])

    yield

    await http_client.aclose()
    if core_v1 is not None:
        await core_v1.api_client.close()
    log.info("Clients HTTP et Kubernetes fermés")


# ---------------------------------------------------------------------------
# Application
# ---------------------------------------------------------------------------
app = FastAPI(
    title="K8s AI Ops Agent",
    description=(
        "Agent d'AIOps qui reçoit les alertes Alertmanager, collecte les "
        "preuves dans Kubernetes et Prometheus, et demande une cause racine "
        "à un modèle de langage local."
    ),
    version="1.0.0",
    lifespan=lifespan,
)


# ---------------------------------------------------------------------------
# Routes
# ---------------------------------------------------------------------------
@app.get("/live", summary="Sonde de vivacité (processus en vie)")
async def live() -> JSONResponse:
    """Sonde de VIVACITÉ : le simple fait que le processus répond.

    Elle ne teste AUCUNE dépendance externe. Une sonde de vivacité doit
    vérifier uniquement ce qu'un redémarrage de pod pourrait réparer : ici,
    le processus Python lui-même.

    Pourquoi cette séparation ? Si la vivacité dépendait d'Ollama, une
    panne d'Ollama redémarrerait l'agent en boucle — sans rien réparer,
    puisque redémarrer l'agent ne fait pas revenir Ollama. Ce défaut a
    été observé pendant le développement : l'agent redémarrait toutes les
    30 secondes parce qu'Ollama n'était pas encore prêt.

    La règle à retenir : **la vivacité dépend de ce que je contrôle, la
    disponibilité dépend de ce que je consomme.**
    """
    return JSONResponse(
        status_code=status.HTTP_200_OK,
        content={"status": "alive"},
    )


@app.get("/ready", summary="Sonde de disponibilité (l'agent peut recevoir des alertes)")
async def ready() -> JSONResponse:
    """Sonde de DISPONIBILITÉ : l'agent peut-il traiter une alerte ?

    Elle ne teste que l'API Kubernetes, la seule dépendance SANS laquelle
    l'agent ne peut rien faire : sans elle, ni pod à examiner, ni verdict,
    ni correction.

    Ollama et Prometheus n'en font PAS partie. Le verdict et l'auto-guérison
    sont décidés par le code avant l'appel au LLM, et les métriques ne sont
    qu'une preuve d'appoint. Si la readiness dépendait d'Ollama, une panne
    d'Ollama (ou le premier démarrage, pendant le téléchargement du modèle)
    retirerait l'agent du Service : Alertmanager ne pourrait plus livrer, et
    l'incident ne serait ni diagnostiqué ni corrigé, alors que ces étapes
    n'ont pas besoin du LLM.

    - **200** : l'agent reçoit et traite les alertes ;
    - **503** : l'API Kubernetes ne répond pas. Le pod sort du Service mais
      n'est pas redémarré (c'est le rôle de /live).

    L'état de toutes les dépendances reste visible dans /health.
    """
    if http_client is None:
        return JSONResponse(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            content={"status": "starting"},
        )
    kubernetes = await _check_kubernetes()
    return JSONResponse(
        status_code=(
            status.HTTP_200_OK if kubernetes["ok"] else status.HTTP_503_SERVICE_UNAVAILABLE
        ),
        content={"status": "ready" if kubernetes["ok"] else "not ready", "kubernetes": kubernetes},
    )


@app.get("/health", summary="État des dépendances (diagnostic humain)")
async def health() -> JSONResponse:
    """État détaillé des dépendances : l'agent peut-il faire TOUT son travail ?

    Ce n'est plus la sonde de disponibilité (voir /ready) : c'est le rapport
    lu par `make agent-health`. Il vérifie :

    - Ollama est-il joignable, et le modèle est-il présent ?
    - Prometheus est-il joignable ?
    - L'API Kubernetes répond-elle ?

    - **200** : tout fonctionne, diagnostic rédigé compris ;
    - **503** : une dépendance est cassée. L'agent continue de recevoir les
      alertes tant que /ready est vert : verdict et correction ont lieu, seul
      le texte du LLM manque (ou les métriques, si Prometheus est en panne).
    """
    if http_client is None:
        return JSONResponse(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            content={"status": "starting", "checks": {}},
        )

    # Les trois vérifications sont indépendantes : on les lance en parallèle.
    # La sonde répond ainsi en max(t1, t2, t3) et non en t1 + t2 + t3, ce qui
    # compte quand une dépendance est lente et que le kubelet attend.
    ollama, prometheus, kubernetes = await asyncio.gather(
        check_ollama_health(http_client, OLLAMA_URL),
        _check_prometheus(),
        _check_kubernetes(),
    )
    checks: Dict[str, Any] = {
        "ollama": {
            "ok": ollama["ok"],
            "models": ollama["models"],
            "error": ollama["error"],
        },
        "prometheus": prometheus,
        "kubernetes": kubernetes,
    }

    model_present = OLLAMA_MODEL in (ollama["models"] or [])
    checks["model_present"] = model_present

    all_ok = all(c.get("ok") for c in checks.values() if isinstance(c, dict))
    healthy = all_ok and model_present

    return JSONResponse(
        status_code=(
            status.HTTP_200_OK if healthy else status.HTTP_503_SERVICE_UNAVAILABLE
        ),
        content={
            "status": "ok" if healthy else "degraded",
            "model": OLLAMA_MODEL,
            "checks": checks,
        },
    )


async def _check_prometheus() -> Dict[str, Any]:
    """Prometheus répond-il sur son endpoint de disponibilité ?"""
    try:
        response = await http_client.get(f"{PROMETHEUS_URL}/-/ready", timeout=5.0)
        ok = response.status_code == 200
        return {"ok": ok, "error": None if ok else f"HTTP {response.status_code}"}
    except Exception as exc:  # noqa: BLE001
        return {"ok": False, "error": str(exc)}


async def _check_kubernetes() -> Dict[str, Any]:
    """Le client Kubernetes peut-il lister les pods du namespace surveillé ?"""
    try:
        if core_v1 is None:
            raise RuntimeError("client Kubernetes non initialisé")
        await core_v1.list_namespaced_pod(
            namespace=WATCHED_NAMESPACE, limit=1, _request_timeout=5.0
        )
        return {"ok": True, "error": None}
    except Exception as exc:  # noqa: BLE001
        return {"ok": False, "error": str(exc)}


def _alert_key(alert: Alert) -> str:
    """Identité d'un incident : l'empreinte Alertmanager + son début.

    `startsAt` distingue deux incidents successifs de la même alerte (elle
    s'est résolue puis a redémarré) : le second doit être analysé.
    """
    identity = alert.fingerprint or json.dumps(alert.labels, sort_keys=True)
    return f"{identity}@{alert.startsAt}"


def _new_alerts(alerts: List[Alert]) -> List[Alert]:
    """Filtre les alertes déjà prises en charge dans la fenêtre d'anti-doublon.

    Les alertes retenues sont marquées immédiatement : deux webhooks reçus
    coup sur coup ne lanceront qu'une analyse.
    """
    now = time.monotonic()
    for key, seen_at in list(_recent_alerts.items()):
        if now - seen_at > DEDUP_WINDOW_S:
            del _recent_alerts[key]

    fresh = []
    for alert in alerts:
        key = _alert_key(alert)
        if key not in _recent_alerts:
            _recent_alerts[key] = now
            fresh.append(alert)
    return fresh


def _bearer_token(request: Request) -> str:
    """Extrait le jeton d'un en-tête `Authorization: Bearer <jeton>`.

    Renvoie une chaîne vide si le schéma n'est pas Bearer : un client qui
    envoie `Basic ...` n'est pas authentifié, il n'y a rien à comparer.
    """
    scheme, _, credentials = request.headers.get("authorization", "").partition(" ")
    if scheme.lower() != "bearer":
        return ""
    return credentials.strip()


def _webhook_is_authorized(request: Request) -> bool:
    """Compare le jeton reçu au jeton attendu, en temps constant.

    `hmac.compare_digest` évite qu'un attaquant déduise le jeton octet par
    octet en mesurant le temps de réponse (attaque temporelle).
    """
    return hmac.compare_digest(_bearer_token(request), WEBHOOK_TOKEN)


@app.post("/webhook", summary="Réception des alertes Alertmanager")
async def webhook(request: Request, background_tasks: BackgroundTasks) -> JSONResponse:
    """Reçoit une notification Alertmanager et lance le diagnostic.

    **Pourquoi la réponse est immédiate.** Alertmanager a un timeout de 10 s
    sur ses notifications. Si ce handler attendait l'inférence du LLM
    (30 à 90 s sur CPU), Alertmanager couperait la connexion, considérerait
    la livraison comme échouée, et **réessaierait** — relançant l'analyse
    en boucle. On répond donc `200` immédiatement et on fait le travail
    dans une tâche de fond.

    **Le code HTTP.** `200` signifie « j'ai bien reçu et pris en charge ».
    Ce n'est pas `202 Accepted` (qui serait plus exact sémantiquement) parce
    qu'Alertmanager ne fait la différence que entre succès et échec — et
    qu'un `202` risque d'être traité comme un échec par certaines versions.

    **Le corps de la requête.** On lit le JSON brut et on le valide
    nous-mêmes avec Pydantic, plutôt que de déclarer le paramètre comme
    modèle FastAPI. Raison : un receiver Alertmanager doit être tolérant.
    Si le payload est invalide, on renvoie `400` avec un message clair —
    Alertmanager le notifiera dans ses logs sans boucler.

    **Les doublons.** Une alerte déjà prise en charge dans les
    `DEDUP_WINDOW_S` dernières secondes n'est pas réanalysée : elle est
    comptée dans `duplicates`.

    **L'authentification.** Alertmanager envoie un jeton `Bearer`, monté
    depuis le Secret `aiops-webhook-token`. Si `WEBHOOK_TOKEN` est absent,
    l'endpoint refuse tout en `503` : un webhook ouvert est un chemin
    d'écriture, pas un simple endpoint de lecture.
    """
    if not WEBHOOK_TOKEN:
        log.error(
            "WEBHOOK_TOKEN absent : /webhook refuse les requêtes. "
            "Vérifier le SealedSecret aiops-webhook-token, puis redémarrer le pod."
        )
        return JSONResponse(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            content={"error": "webhook authentication not configured"},
        )

    if not _webhook_is_authorized(request):
        log.warning("Webhook refusé : jeton absent ou invalide.")
        return JSONResponse(
            status_code=status.HTTP_401_UNAUTHORIZED,
            content={"error": "unauthorized"},
        )

    try:
        raw_body = await request.body()
        payload = json.loads(raw_body)
    except json.JSONDecodeError as exc:
        log.warning("Payload Alertmanager illisible : %s", exc)
        return JSONResponse(
            status_code=status.HTTP_400_BAD_REQUEST,
            content={"error": f"JSON invalide : {exc}"},
        )

    try:
        group = AlertGroup.model_validate(payload)
    except Exception as exc:  # noqa: BLE001
        log.warning("Payload Alertmanager ne respecte pas le format v4 : %s", exc)
        return JSONResponse(
            status_code=status.HTTP_400_BAD_REQUEST,
            content={"error": f"Payload incompatible avec le format v4 : {exc}"},
        )

    firing = group.firing_alerts
    to_analyze = _new_alerts(firing)

    log.info(
        "Webhook reçu : version=%s receiver=%s alerts=%d (firing=%d)",
        group.version,
        group.receiver,
        len(group.alerts),
        len(firing),
    )

    # Journal structuré, jamais le payload brut : les annotations d'une alerte
    # peuvent contenir des URLs internes, des noms d'hôtes ou des extraits de
    # logs. Ce sont aussi les champs qu'un tiers contrôle s'il peut écrire
    # dans une alerte — donc la surface d'injection de prompt. Six champs
    # suffisent à prouver que la chaîne fonctionne.
    log.info(
        "Alertes : %s",
        json.dumps(
            [
                {
                    "alertname": alert.alertname,
                    "status": alert.status,
                    "fingerprint": alert.fingerprint,
                    "startsAt": alert.startsAt,
                    "namespace": alert.labels.get("namespace"),
                    "pod": alert.labels.get("pod"),
                }
                for alert in group.alerts
            ],
            ensure_ascii=False,
        ),
    )

    if not firing:
        log.info("Aucune alerte 'firing' dans le payload : rien à diagnostiquer.")
        return JSONResponse(
            status_code=status.HTTP_200_OK,
            content={"status": "accepted", "analyzed": 0, "reason": "no firing alerts"},
        )

    duplicates = len(firing) - len(to_analyze)
    if duplicates:
        log.info("%d alerte(s) déjà prise(s) en charge récemment : ignorée(s).", duplicates)

    # On planifie le traitement en tâche de fond. FastAPI l'exécutera APRÈS
    # l'envoi de la réponse HTTP.
    if to_analyze:
        background_tasks.add_task(process_alerts, to_analyze)

    return JSONResponse(
        status_code=status.HTTP_200_OK,
        content={
            "status": "accepted",
            "analyzed": len(to_analyze),
            "duplicates": duplicates,
            "alertnames": [a.alertname for a in to_analyze],
        },
    )


# ---------------------------------------------------------------------------
# Traitement en tâche de fond
# ---------------------------------------------------------------------------
async def process_alerts(alerts: List[Alert]) -> None:
    """Traite chaque alerte « firing » : collecte des preuves puis diagnostic.

    Cette fonction est exécutée APRÈS l'envoi de la réponse HTTP. Deux
    conséquences à garder en tête :

    1. **Une exception ici n'affecte pas Alertmanager** (il a déjà reçu son
       200). D'où le try/except global : on loggue, on ne laisse pas
       remonter une trace qui masquerait le contexte.

    2. **Si le pod est redémarré pendant le traitement, la tâche est
       perdue.** Acceptable pour une démonstration ; en production, il
       faudrait une file de travail persistante (Redis, RabbitMQ...). C'est
       une limite connue, documentée dans le README.
    """
    try:
        for alert in alerts:
            await analyze_one_alert(alert)
    except Exception as exc:  # noqa: BLE001
        log.exception("Erreur globale pendant le traitement des alertes : %s", exc)


async def analyze_one_alert(alert: Alert) -> None:
    """Diagnostique une alerte et journalise le résultat."""
    started = datetime.now(timezone.utc)

    log.info("=" * 70)
    log.info(
        "Analyse de l'alerte %s (sévérité=%s, namespace=%s)",
        alert.alertname,
        alert.severity,
        alert.namespace,
    )

    # Un canary retiré par Argo Rollouts : pas de pod à examiner, l'incident
    # est dans l'AnalysisRun. Chemin à part, voir le module `canary`.
    if alert.labels.get("rollout"):
        await analyze_canary_alert(alert, started)
        return

    # Le namespace : on prend celui de l'alerte. S'il est absent — cas
    # réel pour une alerte comme « DemoAppDown », dont la métrique `up`
    # ne porte pas de label namespace — on retombe sur le namespace que
    # l'agent surveille. On ne devine PAS « default » : ce serait analyser
    # l'incident au mauvais endroit, et le RBAC (limité au namespace
    # surveillé) rejetterait la lecture avec un 403.
    namespace = alert.namespace or WATCHED_NAMESPACE
    if alert.namespace is None:
        log.info(
            "Alerte %s sans label namespace : analyse dans le namespace "
            "surveillé (%s)",
            alert.alertname,
            namespace,
        )

    evidence = Evidence(
        alertname=alert.alertname,
        severity=alert.severity,
        namespace=namespace,
        pod_name=alert.pod_name,
        summary=alert.annotations.get("summary", ""),
    )

    # --- 1. Identifier et décrire le pod ------------------------------
    pod = None
    if core_v1 is not None:
        pod, method = await find_target_pod(core_v1, alert, namespace)
        evidence.pod_name = pod.metadata.name if pod else None
        if pod:
            log.info("Pod cible : %s (trouvé via %s)", pod.metadata.name, method)
            evidence.pod_status = summarize_pod_status(pod)
            evidence.last_termination = extract_last_termination(pod)
        else:
            evidence.errors.append("aucun pod identifié")
            log.warning("Aucun pod identifié pour l'alerte %s", alert.alertname)
    else:
        evidence.errors.append("client Kubernetes non initialisé")

    # --- 2. Logs, événements et métriques, en parallèle ---------------
    # Les trois collectes ne dépendent que du pod identifié à l'étape 1 et
    # écrivent chacune dans leur propre champ de `evidence` : on les lance
    # ensemble plutôt que l'une après l'autre.
    collections = []
    if core_v1 is not None:
        if pod:
            collections.append(collect_logs(core_v1, pod, evidence))
        collections.append(collect_events(core_v1, namespace, evidence, evidence.pod_name))
    if http_client is not None:
        collections.append(
            collect_metrics(
                http_client, PROMETHEUS_URL, namespace, evidence, evidence.pod_name
            )
        )
        if evidence.pod_name:
            collections.append(
                collect_pod_logs_from_loki(
                    http_client, LOKI_URL, namespace, evidence.pod_name, evidence
                )
            )
        service = _error_trace_service(alert)
        if service:
            collections.append(
                collect_error_traces(
                    http_client, TEMPO_URL, LOKI_URL, GRAFANA_URL, service, evidence
                )
            )
    await asyncio.gather(*collections)
    evidence.loki_citation = choose_citation(evidence)

    # --- 3. Verdict déterministe -------------------------------------
    # Le code tranche la cause à partir des champs structurés (raison
    # d'arrêt, code de sortie). Le LLM, lui, se contente de rédiger.
    #
    # C'est ce qui empêche un petit modèle de recomposer une histoire plausible
    # mais fausse à partir de données secondaires (comme la limite de
    # mémoire, qui est une constante de configuration et pas un
    # symptôme). Détail dans le module `diagnosis`.
    verdict = diagnose(evidence.last_termination, evidence.pod_status)
    verdict_block = format_verdict_for_prompt(verdict)
    log.info("Verdict déterministe :\n%s", verdict_block)

    # --- 4. Action corrective, décidée par le code --------------------
    # Le code choisit l'action à partir du verdict, jamais à partir du
    # texte du LLM. Elle passe AVANT l'appel au LLM, pour deux raisons :
    # la correction n'attend pas 30 à 90 s d'inférence, et elle a lieu
    # même si Ollama est en panne. Le LLM reçoit ensuite la décision prise,
    # pour l'expliquer.
    container = (evidence.last_termination or {}).get("container")
    action = await remediate(
        apps_v1, pod, verdict, container, AUTOHEAL, custom_objects=custom_objects
    )
    if action is not None:
        log.info("Auto-guérison : %s", json.dumps(action, ensure_ascii=False))
        verdict_block += "\n\n" + format_remediation_for_prompt(action)

    # La ligne de log à citer est choisie par le code (module `telemetry`).
    citation_block = format_citation_for_prompt(evidence.loki_citation)
    if citation_block:
        verdict_block += "\n\n" + citation_block

    # --- 5. Diagnostic rédigé par le LLM ------------------------------
    context = evidence.to_prompt_context()
    log.info(
        "Preuves collectées (%d caractères) :\n%s",
        len(context),
        context,
    )

    result = {"ok": False, "analysis": None, "error": "LLM non appelé"}

    if http_client is not None:
        result = await call_ollama(
            http_client,
            OLLAMA_URL,
            OLLAMA_MODEL,
            context,
            verdict_block,
            timeout=LLM_TIMEOUT,
        )
    # Le LLM a-t-il cité la ligne de lui-même ? Puis le code l'ajoute s'il
    # ne l'a pas fait : la preuve ne dépend pas du modèle.
    llm_quoted = _cited(evidence.loki_citation, result)
    if result.get("analysis"):
        result["analysis"] = attach_citation(result["analysis"], evidence.loki_citation)

    elapsed = (datetime.now(timezone.utc) - started).total_seconds()

    # --- 6. Journalisation du résultat --------------------------------
    log.info("-" * 70)
    if result.get("ok"):
        log.info(
            "DIAGNOSTIC de %s (%.1fs, inférence LLM : %ss) :\n%s",
            alert.alertname,
            elapsed,
            result.get("duration_s"),
            result.get("analysis"),
        )
    else:
        log.error(
            "Diagnostic impossible pour %s (%.1fs) : %s",
            alert.alertname,
            elapsed,
            result.get("error"),
        )

    # Trace structurée : une ligne JSON par incident, facile à extraire
    # pour un tableau de bord ou pour les tests.
    log.info(
        "ANALYSIS_RESULT %s",
        json.dumps(
            {
                "timestamp": started.isoformat(),
                "alertname": alert.alertname,
                "severity": alert.severity,
                "namespace": namespace,
                "pod": evidence.pod_name,
                "last_termination": evidence.last_termination,
                "verdict": (
                    {
                        "code": verdict.code,
                        "cause": verdict.cause,
                        "evidence": verdict.evidence,
                        "confidence": verdict.confidence,
                        "recommended_action": verdict.recommended_action,
                    }
                    if verdict
                    else None
                ),
                # La décision d'auto-guérison, y compris « rien » (désactivée,
                # bloquée par un garde-fou) : null si le verdict n'en appelle
                # aucune.
                "remediation": action,
                "loki_citation": evidence.loki_citation,
                "citation_in_analysis": llm_quoted,
                "error_traces": evidence.error_traces,
                "analysis": result.get("analysis"),
                "llm_ok": result.get("ok"),
                "llm_error": result.get("error"),
                "duration_s": round(elapsed, 2),
                "collection_errors": evidence.errors,
            },
            ensure_ascii=False,
        ),
    )


def _cited(citation, result) -> bool | None:
    """Le texte du LLM reprend-il la ligne citée ? Mesuré avant que le code
    ne l'ajoute (attach_citation) : dit si le modèle a suivi la consigne."""
    if not citation or not result.get("analysis"):
        return None
    # Une ligne coupée se cite aussi sans sa marque de coupure.
    return citation["line"].removesuffix(" [...]") in result["analysis"]


def _error_trace_service(alert: Alert) -> str:
    """Service dont on cherche les traces en erreur, ou "" si l'alerte n'en
    appelle pas."""
    if alert.alertname not in ERROR_TRACE_ALERTS:
        return ""
    return alert.labels.get("component") or alert.labels.get("rollout") or ""


async def analyze_canary_alert(alert: Alert, started: datetime) -> None:
    """Explique pourquoi Argo Rollouts a retiré un canary.

    Le verdict (métrique, valeur mesurée, seuil, commit) est décidé par le
    code à partir de l'AnalysisRun et de l'Application Argo CD. Aucune
    correction : Argo Rollouts a déjà ramené le trafic sur la version
    stable, et une version se corrige dans Git.
    """
    namespace = alert.namespace or WATCHED_NAMESPACE
    rollout = alert.labels["rollout"]
    ctx = await collect_canary(custom_objects, namespace, rollout)
    verdict = diagnose_canary(ctx)
    verdict_block = format_verdict_for_prompt(verdict) + "\n\n" + format_canary_constraint(ctx)

    # Les requêtes que le canary a fait échouer : traces (Tempo) et log
    # d'accès (Loki). Le verdict reste celui de l'AnalysisRun.
    telemetry = Evidence()
    service = _error_trace_service(alert)
    if http_client is not None and service:
        # Seules les requêtes du canary : sa version, pas celle du stable.
        await collect_error_traces(
            http_client,
            TEMPO_URL,
            LOKI_URL,
            GRAFANA_URL,
            service,
            telemetry,
            version=ctx.canary_version or "",
        )
    telemetry.loki_citation = choose_citation(telemetry)
    citation_block = format_citation_for_prompt(telemetry.loki_citation)
    if citation_block:
        verdict_block += "\n\n" + citation_block
    log.info("Verdict déterministe (canary) :\n%s", verdict_block)

    context = f"ALERTE : {alert.alertname}\nSEVERITE : {alert.severity}\n" + ctx.to_prompt_context()
    if telemetry.error_traces:
        context += "\n\n" + format_traces_for_prompt(telemetry.error_traces)
    log.info("Preuves collectées (%d caractères) :\n%s", len(context), context)

    result = {"ok": False, "analysis": None, "error": "LLM non appelé"}
    if http_client is not None:
        result = await call_ollama(
            http_client, OLLAMA_URL, OLLAMA_MODEL, context, verdict_block, timeout=LLM_TIMEOUT
        )
    llm_quoted = _cited(telemetry.loki_citation, result)
    if result.get("analysis"):
        result["analysis"] = attach_citation(result["analysis"], telemetry.loki_citation)
    elapsed = (datetime.now(timezone.utc) - started).total_seconds()

    if result.get("ok"):
        log.info(
            "DIAGNOSTIC de %s (%.1fs) :\n%s", alert.alertname, elapsed, result.get("analysis")
        )
    else:
        log.error(
            "Diagnostic impossible pour %s (%.1fs) : %s",
            alert.alertname,
            elapsed,
            result.get("error"),
        )

    log.info(
        "ANALYSIS_RESULT %s",
        json.dumps(
            {
                "timestamp": started.isoformat(),
                "alertname": alert.alertname,
                "severity": alert.severity,
                "namespace": namespace,
                "pod": None,
                "canary": {
                    "rollout": rollout,
                    "rollout_phase": ctx.rollout_phase,
                    "canary_version": ctx.canary_version,
                    "canary_image": ctx.canary_image,
                    "analysis_run": ctx.analysis_run,
                    "analysis_phase": ctx.analysis_phase,
                    "metrics": [
                        {
                            "name": m.name,
                            "phase": m.phase,
                            "measured": m.measured,
                            "condition": m.condition,
                            "threshold": m.threshold,
                            "failed": m.failed,
                            "failure_limit": m.failure_limit,
                        }
                        for m in ctx.metrics
                    ],
                    "argocd_app": ctx.argocd_app,
                    "revision": ctx.revision,
                },
                "verdict": {
                    "code": verdict.code,
                    "cause": verdict.cause,
                    "evidence": verdict.evidence,
                    "confidence": verdict.confidence,
                    "recommended_action": verdict.recommended_action,
                },
                "remediation": {
                    "status": "none",
                    "reason": "Argo Rollouts a déjà retiré le canary ; correction dans Git.",
                },
                "loki_citation": telemetry.loki_citation,
                "citation_in_analysis": llm_quoted,
                "error_traces": telemetry.error_traces,
                "analysis": result.get("analysis"),
                "llm_ok": result.get("ok"),
                "llm_error": result.get("error"),
                "duration_s": round(elapsed, 2),
                "collection_errors": ctx.errors + telemetry.errors,
            },
            ensure_ascii=False,
        ),
    )
