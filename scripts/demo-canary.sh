#!/usr/bin/env bash
# The platform's story in one command: a broken release is contained, withdrawn
# and explained without manual repair.
#
#   make demo        (about 5 minutes)
#
#   1. Argo CD is told to follow the branch demo/broken-release for orders-api.
#      Its only difference: APP_VERSION=v3 and FAIL_RATE=100.
#   2. Argo Rollouts gives v3 20 % of the traffic, measures its success rate in
#      Prometheus, and withdraws it. k6 counts what users really received.
#   3. The alert reaches the AIOps agent. Its code decides the verdict; the
#      local LLM only writes the explanation.
#   4. Argo CD goes back to the revision it followed before.
#
# Nothing is pushed: it works from a plain clone, without write access. The
# script only changes which revision Argo CD follows for orders-api, and restores
# it on exit, Ctrl-C included.
set -euo pipefail
# shellcheck source=bootstrap/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/../bootstrap/lib.sh"
cd "$REPO_ROOT"
detect_runtime

DEMO_BRANCH="${DEMO_BRANCH:-demo/broken-release}"
APP_DIR=gitops/apps/orders-api
PROM=http://localhost:30093
K=(kubectl --context "kind-$CLUSTER_NAME" --request-timeout=8s)

step() { printf '\n\033[1;36m%s\033[0m\n' "$*"; }
note() { printf '\033[2m%s\033[0m\n' "$*"; }
at() { printf '\033[2m%s\033[0m  %s\n' "$(date +%H:%M:%S)" "$*"; }
red() { printf '\033[1;31m%s\033[0m' "$*"; }
green() { printf '\033[1;32m%s\033[0m' "$*"; }

rollout() { "${K[@]}" -n orders get rollout orders-api -o json; }
# Which revision Argo CD follows for orders-api. The root Application would put
# it back at once, so its automatic sync is suspended meanwhile. Changing the
# root's own manifests instead would block: its sync waits for orders-api to be
# Healthy, and v3 never is.
follow() {
    "${K[@]}" -n argocd patch application orders-api --type merge \
        -p "{\"spec\": {\"source\": {\"targetRevision\": \"$1\"}}}" >/dev/null
}
root_automated() {
    "${K[@]}" -n argocd patch application root --type merge \
        -p "{\"spec\": {\"syncPolicy\": {\"automated\": $1}}}" >/dev/null
}
follow_good_release() { follow "$TARGET" && root_automated "$AUTOMATED"; }
alert_firing() {
    curl -fs -m 5 "$PROM/api/v1/alerts" | jq -e \
        '[.data.alerts[] | select(.labels.alertname == "OrdersApiRolloutAborted")] | length > 0' >/dev/null
}
# The analysis of THIS run: logged after it started, and for the demo commit.
analysis() {
    { "${K[@]}" -n "$NAMESPACE" logs deploy/aiops-agent --since-time="$STARTED" 2>/dev/null || true; } \
        | { grep ANALYSIS_RESULT || true; } | sed 's/^.*ANALYSIS_RESULT //' \
        | jq -c --arg rev "$DEMO_REV" 'select(.alertname == "OrdersApiRolloutAborted" and .canary.revision == $rev)' \
        | tail -n 1
}

# ---------------------------------------------------------------------------
# Checks: refuse to start rather than tell a false story
# ---------------------------------------------------------------------------
for tool in git jq curl python3 kubectl; do
    command -v "$tool" >/dev/null || die "$tool is missing."
done
cluster_ready=$("${K[@]}" -n argocd get application root -o name 2>/dev/null || true)
[[ -n "$cluster_ready" ]] || die "The platform is not running. Start it with: make up"
AUTOMATED=$("${K[@]}" -n argocd get application root -o json | jq -c '.spec.syncPolicy.automated')
[[ "$AUTOMATED" != null ]] || die "The root Application does not sync by itself (interrupted demo?). Run: make up"
[[ "$(rollout | jq -r .status.phase)" == Healthy ]] || die "orders-api is not Healthy. See: make apps"
for ((i = 0; i < 60; i++)); do
    alert_firing || break
    ((i > 0)) || note "Waiting for the alert of a previous run to clear..."
    sleep 5
done
! alert_firing || die "OrdersApiRolloutAborted is still firing."

REPO=$("${K[@]}" -n argocd get application root -o jsonpath='{.spec.source.repoURL}')
TARGET=$("${K[@]}" -n argocd get application orders-api -o jsonpath='{.spec.source.targetRevision}')
FOLLOWED=$("${K[@]}" -n argocd get application orders-api -o jsonpath='{.status.sync.revision}')

# The demo branch must be the deployed release plus the fault, nothing else.
git fetch -q "$REPO" "$DEMO_BRANCH" || die "Cannot fetch $DEMO_BRANCH from $REPO."
DEMO_REV=$(git rev-parse FETCH_HEAD)
git cat-file -e "$FOLLOWED^{commit}" 2>/dev/null || git fetch -q "$REPO" "$FOLLOWED"
tmp=$(mktemp -d)
trap 'rm -r -- "$tmp"' EXIT
git show "$FOLLOWED:$APP_DIR/rollout.yaml" >"$tmp/good.yaml"
python3 scripts/render-version.py v3 100 "$tmp/good.yaml" >"$tmp/want.yaml"
git show "$DEMO_REV:$APP_DIR/rollout.yaml" >"$tmp/demo.yaml"
if ! cmp -s "$tmp/want.yaml" "$tmp/demo.yaml" \
    || ! git diff --quiet "$FOLLOWED" "$DEMO_REV" -- "$APP_DIR" ":!$APP_DIR/rollout.yaml"; then
    die "$DEMO_BRANCH no longer matches the deployed release. Maintainer: merge main into it, then
       python3 scripts/render-version.py v3 100 > /tmp/r.yaml && mv /tmp/r.yaml $APP_DIR/rollout.yaml"
fi
STABLE=$(awk '/name: APP_VERSION/ { getline; gsub(/"/, "", $2); print $2 }' "$tmp/good.yaml")
./scripts/load-test.sh --pull

# ---------------------------------------------------------------------------
# 1. Release
# ---------------------------------------------------------------------------
k6=""
export K6_NAME="platform-demo-k6-$$"
restore() {
    trap - EXIT
    trap '' INT TERM # a second Ctrl-C must not interrupt the way back
    [[ -z "$k6" ]] || "$RUNTIME" rm -f "$K6_NAME" >/dev/null 2>&1 || true
    follow_good_release || warn "Could not restore Argo CD. Run: make up"
    rm -r -- "$tmp"
}
trap restore EXIT
trap 'exit 130' INT TERM

step "1. A broken release arrives through Git"
note "$STABLE serves all the traffic. Only two lines change in Git:"
diff -U0 "$tmp/good.yaml" "$tmp/demo.yaml" | grep -E '^[-+] ' | sed -E 's/^([-+]) +/   \1 /' || true
STARTED=$(date -u +%Y-%m-%dT%H:%M:%SZ)
SECONDS=0
EXPECT_ZERO=0 DURATION=150s ./scripts/load-test.sh >"$tmp/k6" 2>&1 &
k6=$!
root_automated null
follow "$DEMO_REV"
at "Argo CD now follows commit ${DEMO_REV:0:7} ($DEMO_BRANCH)"

# ---------------------------------------------------------------------------
# 2. Canary
# ---------------------------------------------------------------------------
step "2. The canary limits the damage, then withdraws v3"
note "50 requests/s from k6 during the release. v3 must answer 95 % of them correctly."
prev="" seen=0 run="" aborted=0
while ((SECONDS < 300)); do
    r=$(rollout) || { sleep 2; continue; }
    phase=$(jq -r .status.phase <<<"$r")
    weight=$(jq -r '.status.canary.weights.canary.weight // 0' <<<"$r")
    if [[ "$phase" == Progressing || "$phase" == Paused ]] && ((weight > 0)) && [[ "$weight" != "$prev" ]]; then
        at "v3 receives $weight % of the traffic"
        prev=$weight
    fi
    [[ -n "$run" ]] || run=$(jq -r '.status.canary.currentBackgroundAnalysisRunStatus.name // empty' <<<"$r")
    if [[ -n "$run" ]]; then
        mapfile -t values < <("${K[@]}" -n orders get analysisrun "$run" -o json 2>/dev/null | jq -r '
            .status.metricResults[]? | select(.name == "success-rate") | .measurements[]?
            | select(.finishedAt) | "\(.phase) \((.value // "[]" | fromjson | .[0] // 0) * 100 | round)"')
        for ((; seen < ${#values[@]}; seen++)); do
            read -r verdict pct <<<"${values[seen]}"
            if [[ "$verdict" == Successful ]]; then mark=$(green ok); else mark=$(red failed); fi
            at "  measured success rate of v3: $pct %   $mark"
        done
    fi
    if [[ "$phase" == Degraded ]]; then
        # Withdrawn for another reason (Prometheus unreachable...) is not the story.
        [[ "$("${K[@]}" -n orders get analysisrun "$run" -o json | jq -r '.status.metricResults[]? | select(.name == "success-rate") | .phase')" == Failed ]] \
            || die "v3 was withdrawn, but not for its success rate: $(jq -r .status.message <<<"$r")"
        at "$(red "v3 withdrawn") by Argo Rollouts: $STABLE serves all the traffic again"
        aborted=1
        break
    fi
    sleep 2
done
((aborted)) || die "v3 was not withdrawn within 5 minutes."

wait "$k6" || die "k6 failed: $(tail -n 3 "$tmp/k6")"
k6=""
total=$(awk -F': ' '/requêtes envoyées/ { split($2, a, " "); print a[1] }' "$tmp/k6")
failed=$(awk -F': ' '/requêtes en échec/ { split($2, a, " "); print a[1] }' "$tmp/k6")
[[ "$total" =~ ^[1-9][0-9]*$ && "$failed" =~ ^[0-9]+$ ]] || die "Unreadable k6 summary: $(tail -n 3 "$tmp/k6")"
lost_stable=$(awk -v v="$STABLE" '$1 == "réponses" && $2 == v { print $(NF - 2) }' "$tmp/k6")
echo "   Users: $failed of $total requests failed ($(awk -v f="$failed" -v t="$total" 'BEGIN { printf "%.1f", 100 * f / t }') %), ${lost_stable:-?} of them answered by $STABLE"

# ---------------------------------------------------------------------------
# 3. Explanation
# ---------------------------------------------------------------------------
step "3. The agent explains the incident"
note "Prometheus alert -> Alertmanager -> agent. The local LLM runs on the CPU: about a minute."
alerted=0 result=""
deadline=$((SECONDS + 420))
while ((SECONDS < deadline)); do
    if ((!alerted)) && curl -fs -m 5 "$PROM/api/v1/alerts" | jq -e \
        '[.data.alerts[] | select(.labels.alertname == "OrdersApiRolloutAborted" and .state == "firing")] | length > 0' >/dev/null; then
        at "alert OrdersApiRolloutAborted is firing"
        alerted=1
    fi
    result=$(analysis)
    [[ -z "$result" ]] || break
    sleep 3
done
[[ -n "$result" ]] || die "No analysis from the agent. See: make agent-logs"
[[ "$(jq -r .verdict.code <<<"$result")" == CanaryAnalysisFailed ]] || die "Unexpected verdict: $(jq -r .verdict.code <<<"$result")"
jq -e '.llm_ok and ((.analysis // "") != "")' <<<"$result" >/dev/null \
    || die "The verdict arrived, but the LLM wrote no explanation. See: make agent-logs"
at "analysis received"
echo
printf '\033[1m   Verdict, decided by code:\033[0m %s\n' "$(jq -r .verdict.code <<<"$result")"
jq -r '.canary | (.metrics[] | select(.phase == "Failed")
    | "   metric    \(.name) = \((.measured // 0) * 100 | round) %, required \(.condition)"),
    "   commit    \(.revision[0:7])"' <<<"$result"
jq -r '.loki_citation // empty | (.line | try fromjson catch {}) as $l
    | "   log line  \($l.method // "?") \($l.path // "?") -> \($l.status // "?")  (\(.source), trace \(.trace_id[0:16]))"' <<<"$result"
echo
printf '\033[1m   Explanation, written by the LLM (in French):\033[0m\n'
jq -r '.analysis' <<<"$result" | sed '/^Preuve (/,$d' | tr '\n' ' ' | fold -s -w 88 | sed 's/^/   /' | head -n 8
echo

# ---------------------------------------------------------------------------
# 4. Back to the good release
# ---------------------------------------------------------------------------
step "4. Argo CD goes back to the good release"
follow_good_release
back=0
for ((i = 0; i < 90; i++)); do
    if [[ "$("${K[@]}" -n argocd get application root orders-api -o jsonpath='{range .items[*]}{.status.sync.revision} {.status.sync.status} {.status.health.status};{end}')" == "$FOLLOWED Synced Healthy;$FOLLOWED Synced Healthy;" ]]; then
        back=1
        break
    fi
    sleep 2
done
((back)) || die "The platform is not back to ${FOLLOWED:0:7} yet. See: make apps"
served=$(curl -fs -m 5 -o /dev/null -D - -H 'Host: orders.local' http://127.0.0.1:8080/api/orders \
    | tr -d '\r' | awk 'tolower($1) == "x-app-version:" { print $2 }' || true)
[[ "$served" == "$STABLE" ]] || die "Expected $STABLE, got '${served:-no answer}'."
at "orders-api: $(green "$served, Synced, Healthy")"
printf '\n\033[1mContained, withdrawn and explained without manual repair, in %d min %02d s.\033[0m\n' $((SECONDS / 60)) $((SECONDS % 60))
