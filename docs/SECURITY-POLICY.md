# ShipGuard security policy

Applies to all code, images and deployments in this repository. A rule is only listed as "enforced" if a machine blocks the violation.

## Enforced before merge

`main` is protected. These checks must pass:

| Rule | Control |
|---|---|
| No secrets in the repository or its history | Gitleaks |
| Tests pass with at least 80% coverage | pytest |
| No known-vulnerable Python dependencies, direct or indirect | pip-audit |
| No Bandit or Semgrep findings in application code | Bandit, Semgrep |
| Dockerfile and workflows pass configuration checks (CKV_DOCKER_2 and CKV_GHA_7 skipped) | Checkov |

## Enforced before an image is published

| Rule | Control |
|---|---|
| No High or Critical vulnerability that has a fix available | Trivy |
| Images are signed by the release workflow and carry an SBOM attestation | cosign, Syft |
| Image tags cannot be overwritten | ECR immutable tags |
| CI uses short-lived AWS credentials, from `main` only | GitHub OIDC |

## Enforced in the cluster (`staging` and `prod`)

Kyverno rejects pods that:

- use an image not signed by `release.yml` on `main`
- pull from any registry other than the project's ECR repository
- reference an image by tag instead of digest
- lack CPU and memory requests and limits
- run as root or privileged

## Process rules (not enforced by tooling)

- Deploy through Git. Do not `kubectl apply` or edit application resources by hand. Argo CD reverts drift in staging; prod shows it as out of sync.
- Promote to prod only the digest that ran in staging, after reviewing the ZAP report.
- `ENABLE_CHAOS` stays off in prod.
- Write an RCA for every critical alert.

## Fix times

| Severity | Fix or record an exception within |
|---|---|
| Critical | 2 days |
| High | 7 days |
| Medium | 30 days |

Vulnerabilities with no fix available do not block a release. Review them monthly.

## Exceptions

An exception is a pull request that names the finding, the reason, the owner and an expiry date (30 days at most). Suppress only that finding, never the whole scanner.

## Known gaps

- ZAP runs on demand and its warnings do not block promotion.
- Checkov findings for Terraform and Helm are reported but do not block.
- Python dependencies and the base image are not pinned.
- Exception expiry and fix times are tracked by hand.