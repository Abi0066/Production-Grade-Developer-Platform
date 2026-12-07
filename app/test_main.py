"""Tests unitaires de l'application de démonstration.

L'application n'a pas de logique métier, mais elle produit les incidents que
l'agent doit diagnostiquer. Une régression dans `/health`, `/metrics` ou `/oom`
rendrait la démonstration silencieusement fausse : les tests ci-dessous
figent le contrat que le manifest, Prometheus et l'agent consomment.

`/crash` n'est volontairement PAS testé ici : il appelle `os._exit(1)` et
tuerait le process de test. Son comportement est vérifié de bout en bout par
la CI d'infrastructure, qui démarre le conteneur, l'arrête avec SIGTERM et
contrôle le code de sortie.

`OOM_ALLOC_MB` est lu à l'import du module : on le fixe à 8 Mio AVANT
l'import, pour que le test n'alloue pas 120 Mio.
"""

import os

import pytest

os.environ.setdefault("OOM_ALLOC_MB", "8")

from main import app  # noqa: E402  (doit venir après la variable d'environnement)


@pytest.fixture
def client():
    app.config["TESTING"] = True
    with app.test_client() as test_client:
        yield test_client


def test_health_reports_status_and_service(client):
    response = client.get("/health")

    assert response.status_code == 200
    body = response.get_json()
    assert body["status"] == "ok"
    assert body["service"] == "demo-app"
    # Le nom du pod est exposé pour prouver, depuis l'extérieur, qu'une
    # nouvelle image est réellement en service après un rollout.
    assert "pod" in body


def test_oom_allocates_the_configured_amount(client):
    # 8 Mio ici, 120 Mio dans le manifest : c'est la même route, seule la
    # variable d'environnement change.
    response = client.get("/oom")

    assert response.status_code == 200
    assert response.get_json()["allocated_mb"] == 8


def test_metrics_is_prometheus_text(client):
    response = client.get("/metrics")

    assert response.status_code == 200
    assert "text/plain" in response.headers["Content-Type"]
    body = response.get_data(as_text=True)
    # Les deux métriques que Prometheus scrape et que les alertes utilisent.
    assert "demo_app_requests_total" in body
    assert "demo_app_request_duration_seconds" in body


def test_request_counter_is_incremented(client):
    before = _metric_value(client, "demo_app_requests_total", "endpoint", "health")
    client.get("/health")
    after = _metric_value(client, "demo_app_requests_total", "endpoint", "health")

    assert after == before + 1


def test_unknown_route_is_404(client):
    response = client.get("/does-not-exist")

    assert response.status_code == 404


def _metric_value(client, name, label, value):
    """Lit la valeur d'une métrique exposée (échantillon unique)."""
    body = client.get("/metrics").get_data(as_text=True)
    prefix = f'{name}{{{label}="{value}"}} '
    for line in body.splitlines():
        if line.startswith(prefix):
            return float(line[len(prefix):])
    return 0.0
