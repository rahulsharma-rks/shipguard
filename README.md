# ShipGuard

A DevSecOps pipeline for a small Python API on AWS EKS. The API is deliberately simple. The point of the project is the path around it: every change is tested and scanned, the image is signed, deployment goes through Git, and the cluster refuses anything that skipped the pipeline.

**Stack:** FastAPI, Docker, GitHub Actions, Terraform, AWS (EKS, ECR, EC2, S3, SSM, ALB), Helm, Argo CD, Kyverno, Prometheus, Grafana

**Security tooling:** Gitleaks, Bandit, pip-audit, Semgrep, Checkov, Trivy, Syft, cosign, OWASP ZAP

## The problem

Scanning in CI only helps if nothing can go around CI. A developer with cluster access can still run an image that was never scanned. ShipGuard checks in two places: the pipeline blocks bad code and vulnerable images, and the cluster only admits images that the pipeline itself signed.

## Pipeline

```mermaid
flowchart TD
    A["Pull request"] --> B["Tests, secrets, SAST, IaC checks"]
    B --> C["Merge to protected main"]
    C --> D["Build image and scan with Trivy"]
    D --> E["Push to ECR, create SBOM, sign with cosign"]
    E --> F["Pull request: new digest for staging"]
    F --> G["Argo CD deploys to staging"]
    G --> H["ZAP scan from an EC2 instance"]
    H --> I["Pull request: same digest for prod"]
    I --> J["Manual sync in Argo CD"]
```

Kyverno checks every pod admitted to `staging` and `prod`. Prometheus and Grafana watch staging.

## Repository layout

| Path | Contents |
|---|---|
| `app/`, `tests/` | FastAPI service and its tests |
| `.github/workflows/` | `pr.yml` (checks), `release.yml` (build and sign), `dast.yml` (ZAP) |
| `terraform/base/` | ECR, report bucket, GitHub OIDC role. Stays up |
| `terraform/platform/` | VPC, EKS, scanner instance. Destroyed after each session |
| `helm/api/` | Chart for the API |
| `gitops/` | Argo CD applications and per-environment values |
| `policies/` | Kyverno admission policies |
| `monitoring/` | Alert rules and Grafana dashboard |
| `bootstrap.sh`, `teardown.sh` | Set up and remove the cluster add-ons and cluster |

## Built in phases

### Phase 0: Tools
macOS with VS Code, Docker Desktop, AWS CLI, Terraform, kubectl, Helm, GitHub CLI, Trivy, cosign, Syft, Gitleaks, Semgrep, Checkov, Hadolint and the Session Manager plugin.

### Phase 1: API and tests
A FastAPI service with `/health`, `/items/{id}` and `/metrics`. Middleware counts requests by method and status and records latency.

### Phase 2: Container
Multi-stage build on `python:3.13-slim`, running as UID 10001. `pip` is removed from the final image (see "Problems I hit").

### Phase 3: Pull request checks
`main` is protected and four checks are required:

| Check | What it runs |
|---|---|
| `test` | pytest with 80% minimum coverage, Bandit, pip-audit (direct and indirect dependencies) |
| `secrets` | Gitleaks over the full Git history |
| `sast` | Semgrep |
| `iac` | Checkov: blocking for Dockerfile and workflows, report-only for Terraform and Helm |

I proved the gates with a deliberately bad pull request and watched it get blocked.

### Phase 4: Infrastructure
Terraform with state in S3, split into two stacks so the expensive part can be destroyed without losing images. EKS 1.36 in `ap-south-1`, private nodes, one NAT gateway, API endpoint limited to my IP. GitHub Actions uses OIDC, restricted to `main`, so no AWS keys are stored in GitHub.

### Phase 5: Release
On a merge that changes the app: build, fail on fixable High or Critical vulnerabilities, push to ECR (immutable tags), generate a CycloneDX SBOM with Syft, sign the image and attest the SBOM with keyless cosign, then open a pull request with the new digest.

### Phase 6: GitOps
A Helm chart deployed by Argo CD. Staging syncs and self-heals automatically. The pods are non-root, have a read-only filesystem, drop all capabilities and set resource limits.

### Phase 7: Admission policies

| Policy | Rejects a pod that |
|---|---|
| `require-signed-images` | runs an ECR image not signed by `release.yml` on `main` |
| `restrict-registries` | pulls from anywhere except this project's ECR repository |
| `require-digest` | references an image by tag |
| `require-resources` | has no CPU and memory requests and limits |
| `disallow-root-privileged` | runs as root or privileged |

Tested both ways: the signed image is admitted, while `nginx` and an unsigned image pushed to my own repository are denied.

### Phase 8: DAST and production
ZAP runs on an EC2 instance inside the VPC, started through SSM, because the staging load balancer is internal. The report goes to S3. Production gets the exact digest that ran in staging, with no rebuild, and needs a manual sync.

### Phase 9: Monitoring
kube-prometheus-stack, a ServiceMonitor, a Grafana dashboard (request rate, error ratio, p95 latency, CPU) and two alerts:

- `ApiHighErrorRatio`: more than 1% of requests failing for 5 minutes
- `ApiHighLatency`: p95 above 300 ms for 10 minutes

![Grafana dashboard for the staging API, with the error ratio near 0.5 during the failure test](docs/screenshots/grafana-dashboard.png)

![ApiHighErrorRatio in Pending state in Prometheus](docs/screenshots/prometheus-alert-pending.png)

Staging has test endpoints (`/chaos/error`, `/chaos/slow`), enabled by `ENABLE_CHAOS`, to cause failures on purpose. See [the RCA](docs/rca-001.md).

### Phase 10: Evidence and teardown
Documentation, screenshots and `teardown.sh`, which removes the load balancer before destroying the cluster.

## Run it yourself

This creates billable AWS resources. Destroy them when you finish.

1. Fork the repo. Replace `520701146276` with your AWS account ID and `rahulsharma-rks` with your GitHub user, everywhere.
2. Create the Terraform state bucket:
   ```bash
   export ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
   aws s3api create-bucket --bucket shipguard-tfstate-$ACCOUNT_ID --region ap-south-1 \
     --create-bucket-configuration LocationConstraint=ap-south-1
   aws s3api put-bucket-versioning --bucket shipguard-tfstate-$ACCOUNT_ID \
     --versioning-configuration Status=Enabled
   ```
3. On GitHub, allow Actions to create pull requests (Settings, Actions, General) and protect `main` with the four checks.
4. Apply the base stack:
   ```bash
   export TF_VAR_github_sub_prefix=$(gh api repos/{owner}/{repo}/actions/oidc/customization/sub --jq .sub_claim_prefix)
   terraform -chdir=terraform/base init
   terraform -chdir=terraform/base apply
   ```
5. Run the release workflow (`gh workflow run release.yml`) and merge the pull request it opens. Then copy the digest to `gitops/values-prod.yaml` through another pull request.
6. Create the cluster and install everything:
   ```bash
   export TF_VAR_my_ip="$(curl -s https://checkip.amazonaws.com)/32"
   terraform -chdir=terraform/platform init
   terraform -chdir=terraform/platform apply
   ./bootstrap.sh
   ```
7. Sync `api-prod` in Argo CD. When finished, run `./teardown.sh`.

## Verify an image

```bash
cosign verify <account>.dkr.ecr.ap-south-1.amazonaws.com/shipguard-api@<digest> \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com \
  --certificate-identity https://github.com/<user>/shipguard/.github/workflows/release.yml@refs/heads/main
```

## Problems I hit

- **The image scan failed on packages my app never asked for.** They were libraries bundled inside `pip` in the base image. Upgrading `pip` would not have removed them all, so I removed `pip` from the runtime image.
- **The node group hung while creating.** My account plan only allowed certain instance types. The Auto Scaling group activity showed the real error, and I moved to `m7i-flex.large`.
- **The signature policy let an unsigned image through.** It was still in `Audit` mode. The logs showed verification failing as expected, and switching to `Deny` enforced it.
- **Placeholders reached the cluster.** Argo CD could not find the repo, and the registry policy rejected my own image. Both came from unreplaced account and user names.
- **An alert stayed silent during a test.** The new image had not been deployed yet, so the test endpoint returned 404 instead of 500.

## What I would change for a real company

- Terminate TLS on the load balancer.
- Pin Python dependencies with hashes and the base image by digest.
- Make Terraform and Helm findings blocking, with documented exceptions.
- Make ZAP findings and staging health a gate for promotion. Today the scan reports warnings without failing.
- Send alerts to on-call through Alertmanager.
- Run Kyverno with several replicas, since a single one is a risk to every deployment.
- Use a NAT gateway per zone, a private cluster endpoint and separate AWS accounts for staging and prod.