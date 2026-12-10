#!/usr/bin/env bash
#
# last-analysis.sh — Affiche le dernier diagnostic de l'agent, formaté.
#
# L'agent journalise chaque analyse sur une ligne « ANALYSIS_RESULT <json> ».
# Ce script extrait la dernière et n'en garde que les champs utiles : le
# verdict déterministe, la remédiation (dont le conseil à reporter dans Git
# pour un Rollout), pour un canary retiré la métrique en échec et le commit,
# le texte du LLM et la durée. Sans lui, il faut
# découper la ligne à la main avec grep/sed/jq.
#
# Usage : ./scripts/last-analysis.sh [fenêtre]
#   fenêtre : durée remontée dans les logs (défaut 30m, syntaxe kubectl)
set -euo pipefail
# shellcheck source=bootstrap/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/../bootstrap/lib.sh"

WINDOW="${1:-30m}"
LINE=$(kubectl -n "$NAMESPACE" logs deploy/aiops-agent --since="$WINDOW" 2>/dev/null \
    | grep ANALYSIS_RESULT | tail -1 || true)

if [[ -z "$LINE" ]]; then
    die "Aucune analyse dans les $WINDOW dernières minutes."
fi

echo "$LINE" | sed 's/^.*ANALYSIS_RESULT //' | jq -C '{
    alertname,
    verdict: .verdict.code,
    confidence: .verdict.confidence,
    cause: .verdict.cause,
    canary: (if .canary then
        {rollout: .canary.rollout, version: .canary.canary_version,
         analysis_run: .canary.analysis_run,
         failed: [.canary.metrics[] | select(.phase == "Failed")
                  | {name, measured, condition, failed, failure_limit}],
         revision: .canary.revision}
      else null end),
    remediation: (if .remediation then
        {status: .remediation.status, rollout: .remediation.rollout,
         from: .remediation.from, to: .remediation.to, reason: .remediation.reason}
      else null end),
    loki_citation: (if .loki_citation then
        {source: .loki_citation.source, pod: .loki_citation.pod,
         timestamp: .loki_citation.timestamp, trace_id: .loki_citation.trace_id,
         line: .loki_citation.line}
      else null end),
    citation_in_analysis,
    error_traces: [(.error_traces // [])[] | {trace_id, grafana_url}],
    analysis,
    llm_ok,
    duration_s
}'
