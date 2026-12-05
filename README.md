# DevOps Task - build, ship, deploy and observe a small web service

A FastAPI service taken from source to a containerised, scanned, deployed and monitored state:
Docker + Compose, GitHub Actions CI/CD, Terraform on AWS (EC2), Kubernetes (kind) manifests, a full
Prometheus/Grafana/Loki/Alloy stack, and a production-grade health script.

> **Status of evidence.** Everything in this repo was written to be reproducible, but items marked
> **`TODO(evidence)`** (image size, dashboard screenshots, rollout output, workflow run links) must be
> captured by running the commands below; they are intentionally not filled with invented numbers.

## Contents
1. [Architecture](#architecture)
2. [Repository layout](#repository-layout)
3. [Run locally (app + observability)](#run-locally)
4. [Tests, health script, Terraform, Kubernetes](#how-to-run-each-part)
5. [Observability details](#observability)
6. [Design decisions](#design-decisions)
7. [Deployment and rollback strategy](#deployment--rollback-strategy)
8. [Security considerations](#security-considerations)
9. [Monthly AWS cost estimate](#rough-monthly-aws-cost-estimate)
10. [What I would improve](#what-i-would-improve-with-more-time)
11. [AI tools note](#note-on-ai-tools)

## Architecture

```mermaid
flowchart LR
  dev[Developer] -->|PR| pr[PR workflow<br/>ruff, pytest+cov, hadolint,<br/>shellcheck, Trivy CRITICAL gate]
  pr -->|merge to main| main[main workflow<br/>test, multi-arch build,<br/>SBOM, cosign]
  main --> reg[(GHCR<br/>sha + semver tags)]
  main -->|OIDC, no keys| deploy[deploy.yml<br/>staging then production]
  deploy -->|SSM SendCommand| ec2[EC2 + Docker<br/>deploy-app: pull, smoke /health,<br/>auto-rollback]
  reg -->|pull by digest| ec2
  ec2 -->|awslogs driver| cw[(CloudWatch Logs<br/>retention set)]
  tf[Terraform<br/>S3 state + lockfile] -.provisions.-> ec2
  reg -->|kind load / pull| k8s[Kubernetes<br/>Deployment x2, HPA, Ingress]
```

```mermaid
flowchart LR
  app[app :8080<br/>/metrics + JSON logs] -->|scrape 15s| prom[Prometheus<br/>7d / 2GB retention]
  node[node-exporter<br/>host metrics] -->|scrape| prom
  cad[cAdvisor<br/>container metrics] -->|scrape| prom
  docker[(docker.sock)] --> alloy[Alloy<br/>docker discovery,<br/>JSON parse]
  alloy -->|push| loki[Loki<br/>7d retention]
  prom -->|rules| alerts[Alert rules]
  prom --> graf[Grafana :3000<br/>provisioned as code]
  loki --> graf
  user[You] -->|only exposed port| graf
```

## Repository layout

| Path | Purpose |
|---|---|
| `app/`, `tests/` | FastAPI service and unit tests |
| `Dockerfile`, `.dockerignore`, `docker-compose.yml` | Image and local run |
| `docker-compose.monitoring.yml`, `monitoring/` | Prometheus, Grafana, Loki, Alloy, Node Exporter, cAdvisor |
| `.github/workflows/` | `pr.yml`, `main.yml`, reusable `deploy.yml` |
| `terraform/` | EC2, SG, IAM, CloudWatch, S3 backend, OIDC deploy role |
| `k8s/` | Kustomize manifests |
| `scripts/` | `system_health.sh`, `deploy-app.sh` (runs on the EC2 host) |
| `systemd/` | Timer/service (and cron alternative) for the health script |

## Run locally

Prerequisites: Docker with Compose v2.

```bash
cp .env.example .env                  # set GRAFANA_ADMIN_PASSWORD
docker compose -f docker-compose.yml -f docker-compose.monitoring.yml up -d --build
curl localhost:8080/                  # {"message":"Hello from DevOps Task!","status":"running","version":"..."}
```

* App: <http://localhost:8080> (`/`, `/health`, `/metrics`)
* Grafana: <http://localhost:3000>, login with the credentials from `.env`. Dashboards are in the
  **DevOps Task** folder (Application, Host, Containers). Nothing else is published to the host.
* App only (no monitoring): `docker compose up -d --build`.
* Generate traffic and an error spike:
  ```bash
  for i in $(seq 200); do curl -s localhost:8080/ >/dev/null; done
  for i in $(seq 60);  do curl -s localhost:8080/error >/dev/null; done   # fault endpoint is enabled by the monitoring override
  ```

## How to run each part

**Tests** (Python 3.11+):
```bash
python -m venv .venv && . .venv/bin/activate
pip install -r requirements-dev.txt
ruff check . && pytest            # coverage gate: 80%
```

**Health script**:
```bash
./scripts/system_health.sh --help
./scripts/system_health.sh --disk 80 --cpu 90 --mem 85            # text, appended to ./health_log.txt
./scripts/system_health.sh --json --log-file /tmp/health.json.log # JSON
echo $?                                                            # 0 healthy, 1 warning, 2 critical
```
Install on a host: copy the script to `/usr/local/bin`, then `systemd/system-health.{service,timer}` to
`/etc/systemd/system/` and `systemctl enable --now system-health.timer` (every 5 min). Cron alternative:
`systemd/system-health.cron`. Terraform user data installs the timer automatically on EC2.
Rotation: when the log reaches `--max-size` KB (default 1024) it is rotated to `.1 ... .N` (`--keep`, default 5).

**Terraform** (>= 1.10, AWS credentials in your shell):
```bash
# one-time: state bucket (versioned + encrypted); locking uses S3 lockfiles, no DynamoDB needed
aws s3api create-bucket --bucket <unique>-tfstate --region us-east-1
aws s3api put-bucket-versioning --bucket <unique>-tfstate --versioning-configuration Status=Enabled
aws s3api put-bucket-encryption --bucket <unique>-tfstate \
  --server-side-encryption-configuration '{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"AES256"}}]}'

cd terraform
# edit envs/*.backend.hcl (bucket) and envs/*.tfvars (github_repo, initial_image)
terraform init -backend-config=envs/staging.backend.hcl
terraform plan  -var-file=envs/staging.tfvars
terraform apply -var-file=envs/staging.tfvars
terraform output github_deploy_role_arn         # -> GitHub variable AWS_ROLE_ARN
terraform destroy -var-file=envs/staging.tfvars # when finished
```
Switching environment: `terraform init -reconfigure -backend-config=envs/production.backend.hcl` and use
`envs/production.tfvars`. Only the first environment applied in an account sets
`create_github_oidc_provider = true`.

**Kubernetes** (kind):
```bash
kind create cluster --name devops
docker build -t devops-task:1.0.0 --build-arg APP_VERSION=1.0.0 . && kind load docker-image devops-task:1.0.0 --name devops
# optional: ingress-nginx + metrics-server (for Ingress and HPA)
kubectl apply -f k8s/namespace.yaml
kubectl create secret generic devops-task-secrets -n devops-task --from-literal=API_KEY="$(openssl rand -hex 16)"
kubectl apply -k k8s/
kubectl -n devops-task rollout status deploy/devops-task
kubectl -n devops-task port-forward svc/devops-task 8080:80      # no-ingress alternative
```
Secrets: no secret is committed. `k8s/secret.example.yaml` is a template; the real Secret is created
out-of-band (above). Production: External Secrets Operator or Secrets Store CSI Driver backed by AWS Secrets Manager.

### Zero-downtime rolling update and rollback

```bash
docker build -t devops-task:1.1.0 --build-arg APP_VERSION=1.1.0 . && kind load docker-image devops-task:1.1.0 --name devops
# keep a request loop running in another terminal to prove there are no failures:
#   while true; do curl -s -o /dev/null -w "%{http_code}\n" localhost:8080/health; sleep 0.2; done | sort | uniq -c
kubectl -n devops-task set image deploy/devops-task app=devops-task:1.1.0
kubectl -n devops-task rollout status deploy/devops-task
kubectl -n devops-task rollout history deploy/devops-task
kubectl -n devops-task rollout undo deploy/devops-task        # rollback
```
`maxUnavailable: 0` + `maxSurge: 1` + readiness probe means a new pod must be Ready before an old one is
removed; the `preStop` sleep and the app's graceful SIGTERM handling drain in-flight requests.

**TODO(evidence):** paste the actual output of the commands above here (rollout status, history, undo, and the request-loop tally).

## Observability

**Dashboards** (`monitoring/grafana/dashboards/*.json`, provisioned from files; UI edits are disabled):

| Dashboard | Content |
|---|---|
| Application | Request rate, 5xx ratio, p50/p95/p99, instances up, **Loki logs panel under the metrics** (filterable by level) |
| Host | CPU, memory, disk per mountpoint, network, load, disk I/O |
| Containers | CPU, memory working set, **memory as % of limit**, limit, network, logs |

**TODO(evidence):** add screenshots to `docs/screenshots/` and link them here:
`![Application](docs/screenshots/application.png)` `![Host](docs/screenshots/host.png)` `![Containers](docs/screenshots/containers.png)`

**Log labels.** Alloy parses the app's JSON. Only `level` becomes a Loki *label* (about 5 values), together
with `service` and `container` from Docker discovery. `path`, `status` and `method` are stored as
*structured metadata*: still filterable (`{service="app"} | path="/error"`) but not indexed, so they cannot
explode the stream count. Request IDs, user IDs and raw URLs are never labels.

**Retention.** Prometheus: `--storage.tsdb.retention.time=7d` plus a 2GB size cap. Loki: `retention_period: 168h`
enforced by the compactor.

**Alerts** (`monitoring/prometheus/alerts.yml`):

| Alert | Condition | `for` | Why |
|---|---|---|---|
| AppInstanceDown | `up{job="app"} == 0` | 1m | Four missed 15s scrapes; short enough to page fast, long enough to ignore a single dropped scrape or restart. |
| AppHighErrorRate | 5xx ratio > 5% **and** > 0.1 req/s | 5m | 5% is far above the normal ~0% for this service; the traffic floor stops one failed request at 3am from paging; 5m smooths bursts. |
| AppHighLatencyP95 | p95 > 500ms | 10m | Latency is a symptom that is often transient; a longer window avoids flapping. Warning, not page. |
| HostDiskUsageHigh | any real filesystem > 80% | 10m | Disks fill slowly: 80% leaves time to act; 10m ignores temporary spikes like log rotation or image pulls. |
| ContainerMemoryNearLimit | working set > 90% of limit | 5m | Above 90% an OOM-kill is imminent; 5m filters GC/allocation spikes. Limit must be > 0 (unlimited containers are excluded). |

**Mounts and privileges (why).**
* Node Exporter: `/` mounted read-only (`/:/host:ro,rslave`) with `--path.rootfs=/host` for real host disk metrics; `pid: host` for host process/CPU stats. No privileged mode, no capabilities added.
* cAdvisor: read-only `/`, `/var/run`, `/sys`, `/var/lib/docker`, `/dev/disk` to read cgroup and Docker metadata; `/dev/kmsg` device for OOM events. Not `privileged`.
* Alloy: read-only `/var/run/docker.sock` for container discovery and log reads. The socket is read-only at the file level, but Docker API access is still effectively host-level, so only Alloy gets it. Mitigation in production: a docker-socket-proxy limited to `containers` GET endpoints, or node-level agents (DaemonSet reading `/var/log/pods`).
* Grafana is the only service with a published port; the `monitoring` network is `internal: true`.

### Walkthrough: "An error spike appears on the Application dashboard. How do you find the cause?"

1. **Scope it** on *Application*: the 5xx ratio panel shows when it started; "Error rate by path" shows *which route* is failing (e.g. `/error`), and the request-rate panel tells you whether traffic changed at the same time (a deploy vs a traffic surge).
2. **Read the logs in the same view**: the logs panel on that dashboard shares the time range. Set the level filter to `error` and expand a line: JSON fields give `path`, `status`, `duration_ms`, `version` and the exception text. The `version` field shows whether the errors began right after a new release.
3. **Check the cause class** on *Containers*: memory-vs-limit near 100% suggests OOM kills/restarts; CPU saturation suggests throttling. On *Host*, check disk/CPU/memory pressure.
4. **Confirm and act**: if it started with a release, roll back (`deploy-app` already does it automatically on a failed smoke test; otherwise `kubectl rollout undo` or re-run the deploy with the previous digest). Use the alert `AppHighErrorRate` as the trigger and the dashboard as the investigation tool.

## Design decisions

* **Distroless over Alpine.** `gcr.io/distroless/python3-debian12:nonroot`: no shell or package manager (smaller attack surface, far fewer CVEs than a general base), glibc (no musl surprises with Python wheels), nonroot by default. Cost: no `curl`/`sh` to debug or health-check, so the HEALTHCHECK uses the Python interpreter and debugging uses `docker debug`/ephemeral containers. The builder stage must use the same Python minor (3.11) as distroless. The base is pinned by tag; for release builds pin the digest (`docker buildx imagetools inspect`) and let Dependabot/Renovate bump it.
* **EC2 vs ECS vs EKS.** For one small stateless service, EC2 + Docker is the cheapest and simplest target and fits the Free Tier; the IaC and pipeline are what is being demonstrated. ECS Fargate would be my production default (no hosts to patch, native rolling/blue-green, task IAM roles); EKS only when the organisation already runs Kubernetes, because the control plane alone costs about $73/month.
* **SSM instead of SSH.** No inbound port 22, no keys to rotate, every command is IAM-authorised and audited in CloudTrail.
* **Registry: GHCR.** Free, integrated with `GITHUB_TOKEN`. The EC2 pulls a public package, so the instance role needs no registry permissions. With ECR, the instance profile would get `ecr:GetAuthorizationToken` and `ecr:BatchGetImage` on one repository.
* **Tagging.** Every build gets `sha-<full commit>` (traceability), `<semver>-<run number>` (human ordering) and `<semver>` (from the `VERSION` file). Deploys use the immutable **digest**, so what was tested is exactly what runs, and `latest` is never used. Bump `VERSION` for releases.
* **Secrets.** None in git. CI uses GitHub OIDC (no AWS keys) and `GITHUB_TOKEN`. Runtime secrets: Kubernetes Secret created out-of-band (ESO/CSI in production); Grafana password from `.env` (git-ignored) with compose failing fast if unset.
* **Metrics labels.** `path` is the route template (`unmatched` for 404s), so scanners probing random URLs cannot create unbounded series.
* **Alloy + structured metadata** for log fields, as explained under Observability.
* **Terraform state.** S3 with native lockfile (`use_lockfile`, Terraform >= 1.10) rather than DynamoDB, one fewer resource to manage; separate state key per environment.

## Deployment & rollback strategy

1. A PR must pass lint, tests with coverage, hadolint, shellcheck and a Trivy scan that fails on CRITICAL.
2. Merge to `main` re-runs tests, builds `linux/amd64,linux/arm64` with GHA layer cache, generates SBOM/provenance, pushes to GHCR, and signs with cosign (keyless).
3. **Staging** deploys automatically; **production** uses a GitHub Environment with required reviewers, so a human approves promotion of the same digest.
4. The pipeline assumes a scoped IAM role through OIDC and runs `deploy-app <image@digest>` over SSM. The script pulls the image, starts it, polls `/health` for up to 60s, and on failure **restarts the previously recorded image**, re-checks it, and exits non-zero so the workflow fails visibly.
5. Manual rollback: re-run the deploy workflow for an older commit, or run `deploy-app <previous-image>` via SSM (`/opt/devops-task/current_image.previous` records it). Kubernetes: `kubectl rollout undo`.

Known limitation: on a single EC2 host the swap has a few seconds of downtime. Zero-downtime on EC2 needs a second container behind a local proxy or an ASG + ALB with instance refresh; Kubernetes (above) and ECS give it natively.

## Security considerations

* **Secrets:** nothing committed; `.env`, tfstate and `k8s/secret.yaml` are git-ignored; OIDC replaces long-lived keys; Terraform state bucket is encrypted and versioned.
* **Image scanning:** Trivy on every PR (fail on CRITICAL, `ignore-unfixed`), HIGH reported. Distroless base, non-root user (65532), read-only root FS, all capabilities dropped, `no-new-privileges`. Images signed and carry an SBOM.
* **IAM:** instance role = SSM core + `logs:PutLogEvents` on one log group. The GitHub role can only assume from this repo and Environment, may `SendCommand` only with the `AWS-RunShellScript` document on instances tagged with its environment. Some `Describe*` actions need `*` (AWS does not support resource scoping for them).
* **Network:** security group exposes only port 80 (restrict `http_allowed_cidrs`; put an ALB/CloudFront with TLS in front for real traffic). No SSH. IMDSv2 required. Monitoring stack: only Grafana is published, internal Docker network for the rest. For anything beyond a demo, Grafana needs TLS and SSO.
* **Not covered:** HTTPS termination, WAF, runtime security (Falco), network policies in Kubernetes.

## Rough monthly AWS cost estimate

Approximate us-east-1 on-demand list prices (verify with the AWS Pricing Calculator; not measured):

| Item | Production (1 x t3.small) | Staging (1 x t3.micro) |
|---|---|---|
| EC2 | ~$15 | ~$7.5 (free for 12 months on a new account) |
| EBS gp3 20 GB | ~$1.6 | ~$1.6 |
| Public IPv4 | ~$3.7 | ~$3.7 |
| CloudWatch Logs (a few GB ingest, 30d) | ~$1-3 | <$1 |
| S3 state + SSM | ~$0 | ~$0 |
| **Total** | **~$22-25** | **~$13** |

An ALB (~$17-20 more) and a second AZ instance would be added for real HA; Fargate or EKS would change the numbers (EKS control plane alone is ~$73).

## What I would improve with more time

* Blue/green or ASG + ALB for zero-downtime on AWS, with TLS (ACM) and a custom domain.
* Alertmanager routing to Slack, Terraform for the state bucket, and tfsec/checkov + `terraform plan` on PRs.
* Pin GitHub Actions and the distroless base by digest with Renovate; integration test (compose up + smoke) in CI.
* Helm chart with staging/production values; kube-prometheus-stack in the cluster; NetworkPolicies.
* OpenTelemetry tracing to Tempo; SLO-based burn-rate alerts instead of static thresholds.
* Run the Terraform and the pipeline end to end and attach evidence (see TODOs).

## Note on AI tools

I used an AI assistant (Claude) to draft the code and configuration in this repository, and I reviewed and
am responsible for it. What the AI-generated work was checked against in the authoring environment:
the compose files, Kubernetes manifests, workflow files, Prometheus/Loki configs and dashboard JSON were
parsed/validated as YAML/JSON, `docker compose config` succeeded, and `system_health.sh` was executed and
its exit codes, JSON output and rotation observed. Not run in that environment: the unit tests, `docker build`,
shellcheck/hadolint, `terraform validate/plan`, the Kubernetes demo, and the CI workflows. Run them and
record the results before relying on them.

**CI evidence:** test and build-push (multi-arch build, push to GHCR, signing) pass in GitHub Actions: https://github.com/AlaminSheikhNaim/DevOps-Web-Deployment-for-Care-Guide/actions/runs/47566367090. The deploy jobs fail only because no AWS environment is configured.
