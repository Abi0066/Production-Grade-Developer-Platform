# Changelog

Notable changes to the platform, newest first. One entry per phase of [PLAN.md](PLAN.md); each links to its evidence. The history of the imported repositories is in [docs/legacy](docs/legacy/).

## Phase 9: showcase (2026-12-24)

- `make demo`: a broken release is contained, withdrawn and explained, without write access to the repository.
- `make up` works from a fresh clone. Without the owner's sealing key, it creates random Secrets in the cluster.
- README in English and French.
- Removed `canary-demo.sh` and `deploy-version.sh`: Argo CD reverted what they applied by hand.
- Evidence: [09-showcase.txt](docs/evidence/09-showcase.txt)

## Phase 8: infrastructure as code (2026-12-24)

- Optional EKS module next to the VPC, off by default. Never applied.
- CI: `terraform test` against a mocked AWS provider, and tflint. Trivy now scans the EKS module.
- Evidence: [08-terraform.txt](docs/evidence/08-terraform.txt)

## Phase 7: zero downtime (2026-12-24)

- Two replicas for Envoy, Envoy Gateway and Kyverno's admission; disruption budgets; a `preStop` pause on orders-api.
- k6 tests for node drains and upgrades. Requests lost during a drain: 85 % before, none after.
- Evidence: [07-zero-downtime.txt](docs/evidence/07-zero-downtime.txt)

## Phase 6: observability (2026-12-10 to 2026-12-24)

- OpenTelemetry traces in Tempo, pod logs in Loki, linked in Grafana.
- The agent finds a failing request in Tempo and quotes its log line from Loki.
- Evidence: [06a](docs/evidence/06a-telemetry-pipeline.txt), [06b](docs/evidence/06b-agent-cites-loki.txt), [06c](docs/evidence/06c-analysis-quotes-loki.txt)

## Phase 5: security (2026-12-08 to 2026-12-09)

- Agent images signed with keyless cosign; Kyverno refuses unsigned ones.
- Restricted pods, default-deny network policies, Sealed Secrets.
- Evidence: [05a](docs/evidence/05a-signed-images.txt), [05b](docs/evidence/05b-pod-security-network.txt)

## Phase 4: canary and agent (2026-12-08)

- A withdrawn canary raises an alert; the agent reports the metric, the measured value, the threshold and the commit.
- Evidence: [04-canary-agent.txt](docs/evidence/04-canary-agent.txt)

## Phase 3: Gateway API (2026-12-08)

- Envoy Gateway replaces ingress-nginx; Argo Rollouts sets the canary weights on an HTTPRoute.
- Evidence: [03-gateway-api.txt](docs/evidence/03-gateway-api.txt)

## Phase 2: one cluster, one GitOps (2026-12-07)

- One kind cluster, one root Argo CD application. Flux removed.
- orders-api becomes the target of the crash and memory-leak demos.
- Evidence: [02](docs/evidence/02-single-gitops.txt), [02b](docs/evidence/02b-orders-api-failure-modes.txt)

## Phases 0 and 1: preparation and import (2026-12-07)

- k8s-aiops-agent and orders-gitops imported with their history; their tests run in this repository's CI.
- Evidence: [00](docs/evidence/00-prepare.txt), [01](docs/evidence/01-history-import.txt)
