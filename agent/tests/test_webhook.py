"""Tests de la route POST /webhook.

`TestClient` est utilisé sans bloc `with` : le lifespan ne s'exécute pas,
donc aucun appel à Kubernetes ni à Ollama. La tâche de fond est remplacée
pour vérifier ce qui lui est transmis.

Chaque test authentifié passe par la fixture `auth`, qui installe le jeton
attendu et l'en-tête correspondant. Les tests d'authentification eux-mêmes
sont regroupés en bas du fichier.
"""

import pytest
from fastapi.testclient import TestClient

from app import main

TOKEN = "test-token"


@pytest.fixture
def received(monkeypatch):
    batches = []

    async def fake_process_alerts(alerts):
        batches.append(alerts)

    monkeypatch.setattr(main, "process_alerts", fake_process_alerts)
    # L'anti-doublon est un état du module : chaque test part de zéro.
    monkeypatch.setattr(main, "_recent_alerts", {})
    return batches


@pytest.fixture
def auth(monkeypatch):
    """Installe le jeton attendu et renvoie l'en-tête à envoyer."""
    monkeypatch.setattr(main, "WEBHOOK_TOKEN", TOKEN)
    return {"Authorization": f"Bearer {TOKEN}"}


@pytest.fixture
def client():
    return TestClient(main.app)


def test_firing_alert_is_accepted_and_analyzed(client, received, auth):
    payload = {
        "version": "4",
        "receiver": "aiops-agent",
        "alerts": [
            {"status": "firing", "labels": {"alertname": "DemoAppCrashLooping"}},
            {"status": "resolved", "labels": {"alertname": "DemoAppDown"}},
        ],
    }
    response = client.post("/webhook", json=payload, headers=auth)
    assert response.status_code == 200
    assert response.json() == {
        "status": "accepted",
        "analyzed": 1,
        "duplicates": 0,
        "alertnames": ["DemoAppCrashLooping"],
    }
    assert [[a.alertname for a in batch] for batch in received] == [["DemoAppCrashLooping"]]


def test_same_incident_is_analyzed_once(client, received, auth):
    # Alertmanager renvoie tout le groupe quand une alerte y entre : l'alerte
    # déjà diagnostiquée ne doit pas repartir pour une inférence.
    alert = {"status": "firing", "fingerprint": "abc", "startsAt": "2026-01-01T10:00:00Z"}
    newcomer = {"status": "firing", "fingerprint": "def", "startsAt": "2026-01-01T10:01:00Z"}

    client.post("/webhook", json={"alerts": [alert]}, headers=auth)
    second = client.post("/webhook", json={"alerts": [alert, newcomer]}, headers=auth).json()

    assert (second["analyzed"], second["duplicates"]) == (1, 1)
    assert [[a.fingerprint for a in batch] for batch in received] == [["abc"], ["def"]]


def test_new_occurrence_of_same_alert_is_analyzed(client, received, auth):
    # Même empreinte, nouveau `startsAt` : l'incident s'est résolu puis a repris.
    first = {"status": "firing", "fingerprint": "abc", "startsAt": "2026-01-01T10:00:00Z"}
    again = {**first, "startsAt": "2026-01-01T11:00:00Z"}

    client.post("/webhook", json={"alerts": [first]}, headers=auth)
    assert client.post("/webhook", json={"alerts": [again]}, headers=auth).json()["analyzed"] == 1


def test_only_resolved_alerts_trigger_nothing(client, received, auth):
    payload = {"alerts": [{"status": "resolved", "labels": {"alertname": "X"}}]}
    response = client.post("/webhook", json=payload, headers=auth)
    assert response.status_code == 200
    assert response.json()["analyzed"] == 0
    assert received == []


def test_invalid_json_is_rejected(client, received, auth):
    response = client.post(
        "/webhook", content=b"{not json", headers={**auth, "content-type": "application/json"}
    )
    assert response.status_code == 400
    assert received == []


def test_payload_with_wrong_shape_is_rejected(client, received, auth):
    response = client.post("/webhook", json={"alerts": "not-a-list"}, headers=auth)
    assert response.status_code == 400
    assert received == []


# ---------------------------------------------------------------------------
# Authentification
# ---------------------------------------------------------------------------


def test_missing_token_is_rejected_before_parsing(client, received, auth):
    # 401 et non 400 : l'authentification passe AVANT la lecture du corps.
    # Un client non authentifié n'apprend rien de la validité de son payload.
    response = client.post(
        "/webhook", content=b"{not json", headers={"content-type": "application/json"}
    )
    assert response.status_code == 401
    assert received == []


def test_wrong_token_is_rejected(client, received, auth):
    response = client.post(
        "/webhook",
        json={"alerts": [{"status": "firing", "labels": {"alertname": "X"}}]},
        headers={"Authorization": "Bearer not-the-token"},
    )
    assert response.status_code == 401
    assert received == []


def test_wrong_scheme_is_rejected(client, received, auth):
    response = client.post(
        "/webhook",
        json={"alerts": [{"status": "firing", "labels": {"alertname": "X"}}]},
        headers={"Authorization": f"Basic {TOKEN}"},
    )
    assert response.status_code == 401


def test_unconfigured_token_fails_closed(client, received, monkeypatch):
    # Sans jeton configuré, l'endpoint refuse tout : c'est le comportement
    # sûr. Le 503 dit explicitement quoi faire, au lieu de laisser passer.
    monkeypatch.setattr(main, "WEBHOOK_TOKEN", "")
    response = client.post(
        "/webhook", json={"alerts": [{"status": "firing", "labels": {"alertname": "X"}}]}
    )
    assert response.status_code == 503
    assert response.json()["error"] == "webhook authentication not configured"
    assert received == []


def test_probes_do_not_require_auth(client):
    # Les sondes sont appelées par le kubelet, qui n'a pas le jeton : elles
    # doivent rester accessibles sans authentification.
    assert client.get("/health").status_code != 401
    assert client.get("/ready").status_code != 401
    assert client.get("/live").status_code == 200


@pytest.fixture
def deps(monkeypatch):
    """Clients factices : Kubernetes répond, Ollama et Prometheus sont en panne."""

    class FakeCore:
        def __init__(self):
            self.ok = True

        async def list_namespaced_pod(self, **_kwargs):
            if not self.ok:
                raise RuntimeError("API Kubernetes injoignable")

    class DownHttp:
        async def get(self, *_args, **_kwargs):
            raise RuntimeError("connexion refusée")

    core = FakeCore()
    monkeypatch.setattr(main, "core_v1", core)
    monkeypatch.setattr(main, "http_client", DownHttp())
    return core


def test_ready_does_not_depend_on_ollama(client, deps):
    # Ollama et Prometheus en panne : l'agent doit rester dans le Service,
    # car le verdict et la correction ne dépendent pas d'eux.
    response = client.get("/ready")
    assert response.status_code == 200
    assert response.json()["status"] == "ready"
    # /health, lui, signale la panne pour un humain.
    assert client.get("/health").status_code == 503


def test_ready_fails_without_kubernetes(client, deps):
    deps.ok = False
    response = client.get("/ready")
    assert response.status_code == 503
    assert response.json()["status"] == "not ready"


def test_ready_while_starting(client, monkeypatch):
    monkeypatch.setattr(main, "http_client", None)
    assert client.get("/ready").status_code == 503


def test_live_probe_depends_on_nothing(client):
    response = client.get("/live")
    assert response.status_code == 200
    assert response.json() == {"status": "alive"}


def test_canary_alert_takes_the_canary_path(monkeypatch):
    """Une alerte qui nomme un Rollout ne cherche pas de pod et ne corrige rien."""
    import asyncio

    from app.models import Alert

    seen = {}

    async def fake_canary(alert, started):
        seen["rollout"] = alert.labels["rollout"]

    async def no_remediation(*_args, **_kwargs):
        raise AssertionError("un canary retiré ne déclenche aucune correction")

    monkeypatch.setattr(main, "analyze_canary_alert", fake_canary)
    monkeypatch.setattr(main, "remediate", no_remediation)
    alert = Alert(
        labels={
            "alertname": "OrdersApiRolloutAborted",
            "namespace": "orders",
            "rollout": "orders-api",
        }
    )
    asyncio.run(main.analyze_one_alert(alert))
    assert seen == {"rollout": "orders-api"}


def test_canary_alert_end_to_end_logs_the_verdict(monkeypatch, caplog):
    """Collecte, verdict, LLM factice, puis la ligne ANALYSIS_RESULT lue par
    scripts/last-analysis.sh : le vrai câblage, sans cluster."""
    import asyncio
    import json
    import logging
    from datetime import datetime, timezone

    from app.models import Alert
    from tests.test_canary import REVISION, FakeCustomObjects
    from tests.test_telemetry import NOW, TRACE, FakeHTTP, _loki_payload

    prompts = {}

    async def fake_ollama(_http, _url, _model, context, verdict_block, timeout=0):
        prompts["context"], prompts["verdict"] = context, verdict_block
        return {"ok": True, "analysis": "texte du LLM", "error": None, "duration_s": 1.0}

    monkeypatch.setattr(main, "custom_objects", FakeCustomObjects())
    # Tempo trouve une requête en erreur ; Loki a son log d'accès Envoy.
    access_log = '{"status":500,"trace_id":"%s"}' % TRACE
    tempo = {
        "traces": [
            {
                "traceID": TRACE,
                "rootServiceName": "envoy-gateway",
                "rootTraceName": "ingress",
                "startTimeUnixNano": str(int(NOW * 1e9)),
                "durationMs": 2,
            }
        ]
    }
    monkeypatch.setattr(
        main, "http_client", FakeHTTP(loki=_loki_payload(access_log, pod="envoy-1"), tempo=tempo)
    )
    monkeypatch.setattr(main, "call_ollama", fake_ollama)
    alert = Alert(
        labels={
            "alertname": "OrdersApiRolloutAborted",
            "namespace": "orders",
            "rollout": "orders-api",
            "severity": "warning",
        }
    )
    with caplog.at_level(logging.INFO, logger="aiops-agent"):
        asyncio.run(main.analyze_canary_alert(alert, datetime.now(timezone.utc)))

    line = next(r.getMessage() for r in caplog.records if "ANALYSIS_RESULT" in r.getMessage())
    result = json.loads(line.split("ANALYSIS_RESULT ", 1)[1])
    assert result["verdict"]["code"] == "CanaryAnalysisFailed"
    assert result["canary"]["revision"] == REVISION
    assert result["remediation"]["status"] == "none"
    # Le LLM n'a pas cité la ligne : le code l'ajoute au texte publié.
    assert result["analysis"].startswith("texte du LLM\n\nPreuve (Loki, envoy-1")
    assert result["analysis"].endswith(access_log)
    assert result["citation_in_analysis"] is False
    assert result["collection_errors"] == []
    failed = [m for m in result["canary"]["metrics"] if m["phase"] == "Failed"]
    assert failed[0]["name"] == "success-rate" and failed[0]["threshold"] == 0.95
    # Le LLM reçoit le verdict chiffré et la contrainte de citer le commit.
    assert "95.0 %" in prompts["verdict"] and "4f3c2b1" in prompts["verdict"]
    # Phase 6 : la trace en erreur et la ligne de Loki, choisies par le code.
    assert result["error_traces"][0]["trace_id"] == TRACE
    assert result["loki_citation"]["source"] == "loki"
    assert result["loki_citation"]["line"] == access_log
    assert access_log in prompts["verdict"] and TRACE in prompts["context"]
