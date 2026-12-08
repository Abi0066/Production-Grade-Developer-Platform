"""Tests du verdict d'un canary retiré par Argo Rollouts.

Ils figent ce que le code décide seul : la métrique en échec, la valeur
mesurée, le seuil et le commit. Le LLM ne fait que rédiger.

Le Rollout, l'AnalysisRun et l'Application reprennent la forme des objets
réels (champs utiles seulement) relevés pendant la démo v3 FAIL_RATE=100.
"""

import asyncio

import pytest

from app.canary import (
    CanaryContext,
    collect_canary,
    diagnose_canary,
    fill_from_analysis_run,
    fill_from_application,
    fill_from_rollout,
    metric_results,
    parse_condition,
    parse_measurement,
    pick_analysis_run,
)

REVISION = "4f3c2b1a9e8d7c6b5a4f3e2d1c0b9a8f7e6d5c4b"
CANARY_HASH = "7d9f8c6b5"


def rollout(phase="Degraded", pod_hash=CANARY_HASH):
    return {
        "metadata": {
            "name": "orders-api",
            "namespace": "orders",
            "annotations": {
                "argocd.argoproj.io/tracking-id": "orders-api:argoproj.io/Rollout:orders/orders-api"
            },
        },
        "spec": {
            "template": {
                "spec": {
                    "containers": [
                        {
                            "name": "orders-api",
                            "image": "ghcr.io/abi0066/orders-api:sha-367b500",
                            "env": [
                                {"name": "APP_VERSION", "value": "v3"},
                                {"name": "FAIL_RATE", "value": "100"},
                            ],
                        }
                    ]
                }
            }
        },
        "status": {
            "phase": phase,
            "message": "RolloutAborted: Rollout aborted update to revision 3: "
            "Metric \"success-rate\" assessed Failed due to failed (3) > failureLimit (2)",
            "currentPodHash": pod_hash,
            "stableRS": "54958b964d",
        },
    }


def analysis_run(
    name=f"orders-api-{CANARY_HASH}-3",
    pod_hash=CANARY_HASH,
    created="2026-12-08T07:20:00Z",
    success_phase="Failed",
    success_values=("[0]", "[0]", "[0]"),
):
    return {
        "metadata": {
            "name": name,
            "creationTimestamp": created,
            "labels": {"rollouts-pod-template-hash": pod_hash},
            "ownerReferences": [{"kind": "Rollout", "name": "orders-api"}],
        },
        "spec": {
            "metrics": [
                {
                    "name": "success-rate",
                    "successCondition": "result[0] >= 0.95",
                    "failureLimit": 2,
                },
                {
                    "name": "canary-request-volume",
                    "successCondition": "result[0] > 0",
                    "failureLimit": 2,
                },
            ]
        },
        "status": {
            "phase": "Failed",
            "message": (
                "Metric \"success-rate\" assessed Failed due to failed (3) > failureLimit (2)"
            ),
            "metricResults": [
                {
                    "name": "success-rate",
                    "phase": success_phase,
                    "count": len(success_values),
                    "failed": 3 if success_phase == "Failed" else 0,
                    "measurements": [{"phase": success_phase, "value": v} for v in success_values],
                },
                {
                    "name": "canary-request-volume",
                    "phase": "Running",
                    "count": 2,
                    "successful": 2,
                    "measurements": [{"phase": "Successful", "value": "[1.8]"}],
                },
            ],
        },
    }


def application():
    return {"status": {"sync": {"status": "Synced", "revision": REVISION}}}


def context(ar=None):
    ctx = CanaryContext(rollout="orders-api", namespace="orders")
    fill_from_rollout(ctx, rollout())
    fill_from_analysis_run(ctx, ar or analysis_run())
    fill_from_application(ctx, application())
    return ctx


@pytest.mark.parametrize(
    ("condition", "expected"),
    [
        ("result[0] >= 0.95", (">=", 0.95)),
        ("result[0] > 0", (">", 0.0)),
        ("result[0]<=.5", ("<=", 0.5)),
        ("all(result, # >= 0.95)", (None, None)),
        (None, (None, None)),
    ],
)
def test_parse_condition(condition, expected):
    assert parse_condition(condition) == expected


@pytest.mark.parametrize(
    ("value", "expected"),
    [
        ("[0]", 0.0),
        ("[0.4213]", 0.4213),
        ("[0.5 0.1]", 0.5),
        ("0.97", 0.97),
        ("[]", None),
        (None, None),
    ],
)
def test_parse_measurement(value, expected):
    assert parse_measurement(value) == expected


def test_metric_results_join_condition_and_last_measurement():
    results = {m.name: m for m in metric_results(analysis_run(success_values=("[0.5]", "[0.1]")))}
    rate = results["success-rate"]
    assert rate.measured == 0.1
    assert (rate.operator, rate.threshold, rate.failure_limit, rate.failed) == (">=", 0.95, 2, 3)


def test_failed_analysis_cites_rate_threshold_and_commit():
    verdict = diagnose_canary(context())
    assert verdict.code == "CanaryAnalysisFailed"
    assert verdict.confidence == "high"
    # Le taux mesuré, le seuil de 95 % et le commit : la définition de fini
    # de la phase 4.
    assert "success-rate a mesuré 0.0 % (0)" in verdict.cause
    assert "exige >= 95.0 %" in verdict.cause
    assert "Dernier commit synchronisé par Argo CD : 4f3c2b1" in verdict.cause
    assert "v3" in verdict.cause
    assert "failed=3 > failureLimit=2" in verdict.evidence
    assert "successCondition result[0] >= 0.95" in verdict.evidence


def test_failed_analysis_never_proposes_a_cluster_action():
    action = diagnose_canary(context()).recommended_action
    assert "Aucune correction automatique" in action
    assert "Git" in action
    assert "kubectl patch" not in action


def test_metric_error_is_not_a_bad_version():
    ar = analysis_run(success_phase="Error", success_values=("",))
    ar["status"]["metricResults"][0]["error"] = 8
    verdict = diagnose_canary(context(ar))
    assert verdict.code == "CanaryAnalysisError"
    assert verdict.confidence == "medium"
    assert "8 erreurs" in verdict.cause


def test_abort_without_readable_analysis():
    ctx = CanaryContext(rollout="orders-api", namespace="orders")
    fill_from_rollout(ctx, rollout())
    verdict = diagnose_canary(ctx)
    assert verdict.code == "CanaryAborted"
    assert "Argo CD : inconnu" in verdict.cause


def test_pick_analysis_run_prefers_current_canary_hash():
    old = analysis_run(name="orders-api-aaaa-2", pod_hash="aaaa", created="2026-12-08T07:25:00Z")
    current = analysis_run()
    other_owner = analysis_run(name="other-1", created="2026-12-08T07:30:00Z")
    other_owner["metadata"]["ownerReferences"] = [{"kind": "Rollout", "name": "other"}]
    picked = pick_analysis_run([old, current, other_owner], "orders-api", CANARY_HASH)
    assert picked["metadata"]["name"] == current["metadata"]["name"]
    # Hash connu sans AnalysisRun : rien, plutôt que l'analyse d'une autre
    # version (abandon manuel avant analyse, AnalysisRun purgé).
    assert pick_analysis_run([old], "orders-api", CANARY_HASH) is None
    # Sans hash connu : le plus récent du Rollout.
    latest = pick_analysis_run([current, old], "orders-api", None)
    assert latest["metadata"]["name"] == "orders-api-aaaa-2"


def test_rollout_fields():
    ctx = context()
    assert ctx.canary_version == "v3"
    assert ctx.argocd_app == "orders-api"
    assert ctx.short_revision == "4f3c2b1"
    text = ctx.to_prompt_context()
    assert "COMMIT SYNCHRONISE PAR ARGO CD : " + REVISION in text
    assert "METRIQUE success-rate : phase=Failed" in text


class FakeCustomObjects:
    """Le client CustomObjectsApi, réduit aux deux appels utilisés."""

    def __init__(self, fail_app=False):
        self.fail_app = fail_app
        self.calls = []

    async def get_namespaced_custom_object(self, group, version, namespace, plural, name):
        self.calls.append((namespace, plural, name))
        if plural == "rollouts":
            return rollout()
        if plural == "applications":
            if self.fail_app:
                raise RuntimeError("403 Forbidden")
            return application()
        raise AssertionError(plural)

    async def list_namespaced_custom_object(self, group, version, namespace, plural):
        self.calls.append((namespace, plural, None))
        return {"items": [analysis_run()]}


def test_collect_canary_reads_rollout_run_and_application():
    client = FakeCustomObjects()
    ctx = asyncio.run(collect_canary(client, "orders", "orders-api"))
    assert ctx.errors == []
    assert ctx.revision == REVISION
    assert ctx.analysis_run == f"orders-api-{CANARY_HASH}-3"
    assert ("argocd", "applications", "orders-api") in client.calls


def test_collect_canary_keeps_going_without_the_commit():
    ctx = asyncio.run(collect_canary(FakeCustomObjects(fail_app=True), "orders", "orders-api"))
    assert ctx.revision is None
    assert any("Application Argo CD" in e for e in ctx.errors)
    verdict = diagnose_canary(ctx)
    assert verdict.code == "CanaryAnalysisFailed"
    assert "Argo CD : inconnu" in verdict.cause
    assert "revert du commit inconnu" not in verdict.recommended_action


def test_real_failed_analysis_run_from_the_v3_demo():
    """L'AnalysisRun relevé sur le cluster après v3 FAIL_RATE=100 (phase 3)."""
    import json
    from pathlib import Path

    real = json.loads((Path(__file__).parent / "analysisrun_v3_failed.json").read_text())
    ctx = CanaryContext(rollout="orders-api", namespace="orders")
    fill_from_rollout(ctx, rollout(pod_hash="5c55f6f5c8"))
    # La sélection par hash, sur l'objet réel et un AnalysisRun plus ancien
    # d'une autre version.
    older = analysis_run(name="orders-api-54958b964d-3", pod_hash="54958b964d")
    assert pick_analysis_run([older, real], "orders-api", ctx.canary_hash) is real
    fill_from_analysis_run(ctx, real)
    fill_from_application(ctx, application())
    verdict = diagnose_canary(ctx)
    assert verdict.code == "CanaryAnalysisFailed"
    assert "success-rate a mesuré 0.0 % (0)" in verdict.cause
    assert "exige >= 95.0 %" in verdict.cause
    assert "failed=3 > failureLimit=2" in verdict.evidence
    volume = next(m for m in ctx.metrics if m.name == "canary-request-volume")
    # `failed: null` dans l'objet réel : compté comme 0, pas comme une erreur.
    assert (volume.phase, volume.failed, volume.errors) == ("Successful", 0, 0)


def test_metric_cited_by_the_analysis_message_wins():
    ar = analysis_run()
    volume = ar["status"]["metricResults"][1]
    volume.update({"phase": "Failed", "failed": 3})
    # L'ordre des résultats ne décide pas : le message cite success-rate.
    ar["status"]["metricResults"].reverse()
    assert "success-rate a mesuré" in diagnose_canary(context(ar)).cause


def test_evidence_states_failure_limit_only_when_exceeded():
    ar = analysis_run(success_values=("[0.5]",))
    ar["status"]["metricResults"][0]["failed"] = 1
    evidence = diagnose_canary(context(ar)).evidence
    assert "failed=1" in evidence
    assert "failureLimit" not in evidence


def test_prompt_context_gives_readable_rate_and_threshold():
    text = context().to_prompt_context()
    assert "(soit 0.0 % (0))" in text
    assert "(seuil >= 95.0 % (0.95))" in text
