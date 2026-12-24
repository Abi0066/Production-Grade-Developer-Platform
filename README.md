# Production-Grade Developer Platform

[Version française](README.fr.md)

A Kubernetes platform where a broken release withdraws itself and an AI agent explains why. Argo CD deploys it all from Git, and the measured results link to raw command output.

![make demo: a broken v3 is released, limited to 20 % of the traffic, withdrawn, then explained by the agent](docs/media/demo.gif)

*A real run of `make demo`, with the waiting time cut. The unedited output is in [09-showcase.txt](docs/evidence/09-showcase.txt).*

## Measured results

| What happens, under 50 requests/s | Result |
|---|---|
| Upgrade from v1 to v2 | 0 of 16,500 requests lost |
| Drain of either worker node | 0 of 13,501 requests lost, 85 % before the fixes |
| Release of a v3 that fails every request | Withdrawn after 85 s; only the canary's 20 % share of the traffic was exposed |

Method, raw output and limits: [07-zero-downtime.txt](docs/evidence/07-zero-downtime.txt).

## How it works

```mermaid
flowchart LR
  dev[Commit] --> ci[CI: tests, Trivy, cosign]
  ci --> ghcr[(GHCR: signed images)]
  dev --> git[(Git: gitops/)]
  git --> argo[Argo CD]

  subgraph cluster[kind cluster, 3 nodes]
    argo --> kyverno{Kyverno: signed?}
    kyverno --> rollout["Argo Rollouts canary: 20, 50, 100 %"]
    users[Users] --> envoy[Envoy Gateway]
    envoy -->|weights set by the canary| rollout
    rollout --> prom[Prometheus]
    envoy --> obs[Loki and Tempo]
    prom -->|"success rate below 95 %: withdraw"| rollout
    prom -->|alert| agent[AIOps agent]
    obs --> agent
    agent --> llm[Ollama, local LLM]
  end

  ghcr --> kyverno
```

1. **Release.** Argo CD applies what Git says and reverts manual changes.
2. **Canary.** Argo Rollouts sends 20 % of the traffic to the new version and measures its success rate in Prometheus. Three bad measurements withdraw it.
3. **Explanation.** The alert reaches the agent. Its code decides the verdict: metric, measured value, threshold, commit. It then finds a failing request in Tempo and its log line in Loki. The LLM only writes the text.

That last split is the main design rule: **code decides, the LLM explains.** The model cannot trigger an action, and the evidence stays in the report even when the model leaves it out.

## Try it

You need Linux, rootless Podman (or Docker), `git`, `make`, `jq`, `curl`, `openssl` and `python3`. It was tested on Fedora with Podman and 30 GB of RAM. Nothing to fork, no account, no secret to provide.

```bash
git clone https://github.com/Abi0066/Production-Grade-Developer-Platform.git
cd Production-Grade-Developer-Platform
make setup   # installs kind and kubectl in ~/.local/bin, without root
make up      # creates the cluster, then Argo CD deploys everything from Git
make demo    # the story above, about 4 minutes
```

`~/.local/bin` must be in your `PATH`. The first `make up` downloads the images and the LLM: allow up to 25 minutes. If the inotify limits are too low, it stops and prints the commands to run as root.

| Command | What it does |
|---|---|
| `make demo-drain` | Drains a worker node under load and counts the lost requests |
| `make demo-oom` | Leaks memory in one pod until Kubernetes kills it; the agent diagnoses it |
| `make apps`, `make ports` | State of the Argo CD applications, access URLs |
| `make validate` | Checks scripts, manifests, alert rules and Terraform, in containers |
| `make down` | Deletes the cluster |

## What is inside

| Area | Tools | Evidence |
|---|---|---|
| GitOps | Argo CD, one root application | [02](docs/evidence/02-single-gitops.txt) |
| Progressive delivery | Argo Rollouts, Gateway API, Envoy Gateway | [03](docs/evidence/03-gateway-api.txt) |
| AIOps | Python agent, Ollama, deterministic verdicts | [04](docs/evidence/04-canary-agent.txt), [06c](docs/evidence/06c-analysis-quotes-loki.txt) |
| Supply chain | Trivy, keyless cosign signatures, SBOM; Kyverno refuses unsigned agent images | [05a](docs/evidence/05a-signed-images.txt) |
| Runtime security | Restricted pods, default-deny network policies, Sealed Secrets | [05b](docs/evidence/05b-pod-security-network.txt) |
| Observability | OpenTelemetry, Prometheus, Loki, Tempo, Grafana | [06a](docs/evidence/06a-telemetry-pipeline.txt), [06b](docs/evidence/06b-agent-cites-loki.txt) |
| Zero downtime | Redundant gateway and admission, disruption budgets, k6 | [07](docs/evidence/07-zero-downtime.txt) |
| Infrastructure as code | Terraform VPC and optional EKS module, plan tested against a mocked AWS | [08](docs/evidence/08-terraform.txt) |

## Problems worth telling

- **An analysis that called a dead release healthy.** Wrapping the whole Prometheus query in `or vector(1)` protects a cold start. But when every request fails there is no 2xx series, so the ratio is empty and the fallback answers 100 %. The success count now falls back to 0 before the division.
- **A security control that caused the outage.** Kyverno refuses every pod when it cannot answer. Kyverno and the gateway each had one replica, on the drained node: the gateway stopped, and nothing could start it elsewhere. 85 % of requests were lost. The refusal stays, since it keeps unsigned images out. Both became redundant instead.
- **Requests lost by a clean shutdown.** A stopping pod closed its port before Envoy knew it was leaving. A 10-second `preStop` pause lets Envoy learn first.
- **Checks that passed without checking.** Trivy found nothing in the EKS module because the module was disabled, and an upgrade test could succeed without deploying anything. Both now fail when they should.
- **An LLM that forgets the evidence.** The local model left out the log line it was asked to quote. The code now adds it.

## Limits

- It runs on one machine, with a single control plane. Drains are tested; the sudden loss of a node is not.
- The EKS module has never been applied. Its plan is checked against a mocked AWS, which knows nothing about quotas, IAM permissions or regional availability.
- On a CPU, the local LLM takes about a minute, and its explanations are in French.
- The repository's Secrets are sealed for the owner's cluster. A fresh clone gets random ones, generated in its own cluster.

## Repository

`gitops/` is the desired state, `agent/` the AIOps agent, `terraform/` the AWS part, `bootstrap/` the only manual step, `scripts/` the demos and tests, `docs/evidence/` the proofs. The demo application lives in [orders-api](https://github.com/Abi0066/orders-api). History: [CHANGELOG.md](CHANGELOG.md). Plan and decisions, in French: [PLAN.md](PLAN.md).

To run your own fork, replace the repository URL in `gitops/`, then create your sealing key with `NEW_KEY=1 make seal-secrets` (needs `kubeseal`), commit and push. If a cluster is already running without a key, run `make down` first. Back up `~/.config/production-grade-platform/sealed-secrets/`: without that key, the Secrets in Git cannot be decrypted.

License: [MIT](LICENSE)
