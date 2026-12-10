"""Tests du module telemetry : requêtes Loki et Tempo, ligne citée."""

import asyncio
from types import SimpleNamespace as NS

from app.collector import Evidence
from app.telemetry import (
    collect_error_traces,
    collect_pod_logs_from_loki,
    format_citation_for_prompt,
    grafana_trace_url,
    pick_citation,
    pod_logql,
)

NOW = 1_800_000_000.0
TRACE = "0af7651916cd43dd8448eb211c80319c"


def _response(payload):
    return NS(raise_for_status=lambda: None, json=lambda: payload)


def _loki_payload(*lines, pod="orders-api-1"):
    values = [[str(int((NOW - 60 + i) * 1e9)), line] for i, line in enumerate(lines)]
    # Loki renvoie les lignes les plus récentes d'abord (direction backward).
    values.reverse()
    return {
        "data": {
            "result": [
                {
                    "stream": {"k8s_pod_name": pod, "k8s_container_name": "orders-api"},
                    "values": values,
                }
            ]
        }
    }


class FakeHTTP:
    """Client HTTP minimal : Loki et Tempo, réponses fixes."""

    def __init__(self, loki=None, tempo=None, fail=None):
        self.calls = []
        self.loki = loki or {"data": {"result": []}}
        self.tempo = tempo or {"traces": []}
        self.fail = fail

    async def get(self, url, params, timeout):
        self.calls.append((url, params))
        if self.fail and self.fail in url:
            raise RuntimeError(f"{self.fail} down")
        if "/loki/" in url:
            return _response(self.loki)
        return _response(self.tempo)


def test_pod_logql_escapes_values_from_the_alert():
    expected = '{k8s_namespace_name="orders", k8s_pod_name="x\\"} |= \\""}'
    assert pod_logql("orders", 'x"} |= "') == expected


def test_citation_prefers_the_latest_error_line():
    lines = [
        {"timestamp": "t1", "pod": "p", "container": "c", "line": "server started"},
        {
            "timestamp": "t2",
            "pod": "p",
            "container": "c",
            "line": "chaos: crash requested, exiting with code 1",
        },
        {"timestamp": "t3", "pod": "p", "container": "c", "line": "server started"},
    ]
    assert pick_citation(lines)["line"] == "chaos: crash requested, exiting with code 1"


def test_citation_matches_envoy_5xx_access_log():
    ok = '{"status":200,"trace_id":"a"}'
    failed = '{"status":500,"trace_id":"b"}'
    lines = [
        {"timestamp": "t1", "pod": "p", "container": "envoy", "line": failed},
        {"timestamp": "t2", "pod": "p", "container": "envoy", "line": ok},
    ]
    assert pick_citation(lines)["line"] == failed


def test_citation_falls_back_to_last_line_and_handles_empty():
    lines = [{"timestamp": "t1", "pod": "p", "container": "c", "line": "listening on 3000"}]
    assert pick_citation(lines)["line"] == "listening on 3000"
    assert pick_citation([]) is None


def test_pod_logs_come_from_loki_in_time_order():
    http = FakeHTTP(loki=_loki_payload("start", "chaos: leaking 10 MiB/s"))
    evidence = Evidence()
    asyncio.run(collect_pod_logs_from_loki(http, "http://loki", "orders", "orders-api-1", evidence))

    url, params = http.calls[0]
    assert url == "http://loki/loki/api/v1/query_range"
    assert params["query"] == '{k8s_namespace_name="orders", k8s_pod_name="orders-api-1"}'
    assert [e["line"] for e in evidence.loki_logs] == ["start", "chaos: leaking 10 MiB/s"]
    assert evidence.loki_citation["source"] == "loki"
    assert evidence.loki_citation["line"] == "chaos: leaking 10 MiB/s"
    assert "LOGS LOKI" in evidence.to_prompt_context()


def test_loki_failure_is_reported_not_raised():
    evidence = Evidence()
    http = FakeHTTP(fail="loki")
    asyncio.run(collect_pod_logs_from_loki(http, "http://loki", "orders", "p", evidence))
    assert evidence.loki_citation is None
    assert any("Loki" in e for e in evidence.errors)


def test_error_traces_link_to_grafana_and_cite_the_access_log():
    # Tempo retire les zéros de tête de l'identifiant ; les logs d'Envoy les gardent.
    short = TRACE.lstrip("0")
    tempo = {
        "traces": [
            {
                "traceID": short,
                "rootServiceName": "envoy-gateway",
                "rootTraceName": "ingress",
                "startTimeUnixNano": str(int(NOW * 1e9)),
                "durationMs": 3,
            }
        ]
    }
    access_log = '{"status":500,"trace_id":"%s","path":"/api/orders"}' % TRACE
    http = FakeHTTP(loki=_loki_payload(access_log, pod="envoy-platform-1"), tempo=tempo)
    evidence = Evidence()
    asyncio.run(
        collect_error_traces(
            http, "http://tempo", "http://loki", "http://grafana", "orders-api", evidence
        )
    )

    tempo_url, tempo_params = http.calls[0]
    assert tempo_url == "http://tempo/api/search"
    assert tempo_params["q"] == '{ resource.service.name = "orders-api" && status = error }'
    loki_params = http.calls[1][1]
    assert TRACE in loki_params["query"]

    assert evidence.error_traces[0]["trace_id"] == TRACE
    assert evidence.error_traces[0]["grafana_url"].startswith("http://grafana/explore?")
    assert evidence.loki_citation["trace_id"] == TRACE
    assert evidence.loki_citation["line"] == access_log

    block = format_citation_for_prompt(evidence.loki_citation)
    assert access_log in block and TRACE in block


def test_no_error_trace_is_reported():
    evidence = Evidence()
    asyncio.run(
        collect_error_traces(
            FakeHTTP(), "http://tempo", "http://loki", "http://g", "orders-api", evidence
        )
    )
    assert evidence.error_traces == []
    assert evidence.loki_citation is None
    assert any("aucune trace" in e for e in evidence.errors)


def test_grafana_url_carries_the_trace_id():
    assert TRACE in grafana_trace_url("http://g", TRACE)
