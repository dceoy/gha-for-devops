# gha-for-devops

Reusable GitHub Actions workflows for CI/CD, security, infrastructure, and developer automation.

[![CI](https://github.com/dceoy/gha-for-devops/actions/workflows/ci.yml/badge.svg)](https://github.com/dceoy/gha-for-devops/actions/workflows/ci.yml)

## Usage

Call a reusable workflow from a job in your repository:

```yaml
name: YAML lint
on:
  pull_request:

jobs:
  lint:
    uses: dceoy/gha-for-devops/.github/workflows/yaml-lint.yml@9e394d7c18b3a00fb853cd3c693cc4eeb5f0c825 # v2.3.0
```

Use an immutable full commit SHA (with a release-version comment) in production. Set `with:`, `secrets:`, and `permissions:` as documented in the workflow file.

## Reusable Workflows

See each workflow for inputs, secrets, permissions, and defaults.

| Workflow File                                                                                                    | Description                                                       |
| ---------------------------------------------------------------------------------------------------------------- | ----------------------------------------------------------------- |
| [agent-skills-package.yml](.github/workflows/agent-skills-package.yml)                                           | Agent skills packaging                                            |
| [ansible-lint.yml](.github/workflows/ansible-lint.yml)                                                           | Ansible lint                                                      |
| [aws-cloudformation-lint.yml](.github/workflows/aws-cloudformation-lint.yml)                                     | AWS CloudFormation lint                                           |
| [aws-codebuild-run.yml](.github/workflows/aws-codebuild-run.yml)                                                 | AWS CodeBuild project execution                                   |
| [aws-parameter-store-update.yml](.github/workflows/aws-parameter-store-update.yml)                               | AWS Parameter Store value updates                                 |
| [bats-test.yml](.github/workflows/bats-test.yml)                                                                 | Bats tests                                                        |
| [checkov.yml](.github/workflows/checkov.yml)                                                                     | Checkov scan                                                      |
| [claude-code-bot.yml](.github/workflows/claude-code-bot.yml)                                                     | Claude Code mention bot                                           |
| [container-security.yml](.github/workflows/container-security.yml)                                               | Container security scan and signature verification                |
| [dependabot-auto-merge.yml](.github/workflows/dependabot-auto-merge.yml)                                         | Dependabot auto-merge                                             |
| [docker-build-and-push.yml](.github/workflows/docker-build-and-push.yml)                                         | Docker image build and push                                       |
| [docker-build-with-multi-targets.yml](.github/workflows/docker-build-with-multi-targets.yml)                     | Docker image build and save for multiple build targets            |
| [docker-buildx-bake.yml](.github/workflows/docker-buildx-bake.yml)                                               | Docker image build from a bake definition file                    |
| [docker-lint-and-scan.yml](.github/workflows/docker-lint-and-scan.yml)                                           | Dockerfile lint and security scan                                 |
| [docker-manifest-merge.yml](.github/workflows/docker-manifest-merge.yml)                                         | Docker multi-platform manifest merge                              |
| [docker-pull-from-aws.yml](.github/workflows/docker-pull-from-aws.yml)                                           | Docker image pull from AWS                                        |
| [docker-save-and-terraform-deploy-to-aws.yml](.github/workflows/docker-save-and-terraform-deploy-to-aws.yml)     | Docker image save and resource deployment to AWS using Terraform  |
| [gcloud-infra-manager-deployments.yml](.github/workflows/gcloud-infra-manager-deployments.yml)                   | Deployment of Google Cloud resources using Infrastructure Manager |
| [gh-secure.yml](.github/workflows/gh-secure.yml)                                                                 | GitHub repository security status with gh secure                  |
| [github-action-release-pins.yml](.github/workflows/github-action-release-pins.yml)                               | GitHub Actions release pin updates                                |
| [github-actions-lint-and-scan.yml](.github/workflows/github-actions-lint-and-scan.yml)                           | GitHub Actions workflow and action lint and security scan         |
| [github-codeql-analysis.yml](.github/workflows/github-codeql-analysis.yml)                                       | GitHub CodeQL analysis                                            |
| [github-major-version-tag.yml](.github/workflows/github-major-version-tag.yml)                                   | Major version tag on GitHub                                       |
| [github-pages-deploy.yml](.github/workflows/github-pages-deploy.yml)                                             | GitHub Pages artifact deployment                                  |
| [github-pr-branch-aggregation.yml](.github/workflows/github-pr-branch-aggregation.yml)                           | Aggregation of open pull request branches                         |
| [github-release.yml](.github/workflows/github-release.yml)                                                       | GitHub release                                                    |
| [go-package-lint-and-scan.yml](.github/workflows/go-package-lint-and-scan.yml)                                   | Go lint and security scan                                         |
| [go-package-release-on-github.yml](.github/workflows/go-package-release-on-github.yml)                           | Go package release on GitHub                                      |
| [go-package-test.yml](.github/workflows/go-package-test.yml)                                                     | Go package tests                                                  |
| [html-lint-and-scan.yml](.github/workflows/html-lint-and-scan.yml)                                               | HTML/CSS lint and security scan                                   |
| [hugo-deploy-to-gh-pages.yml](.github/workflows/hugo-deploy-to-gh-pages.yml)                                     | Hugo site build and GitHub Pages deployment                       |
| [joern.yml](.github/workflows/joern.yml)                                                                         | Static analysis with Joern                                        |
| [json-lint.yml](.github/workflows/json-lint.yml)                                                                 | JSON lint                                                         |
| [json-schema-validation.yml](.github/workflows/json-schema-validation.yml)                                       | Schema validation for JSON                                        |
| [markdown-format-and-pr.yml](.github/workflows/markdown-format-and-pr.yml)                                       | Formatting for Markdown                                           |
| [markdown-lint.yml](.github/workflows/markdown-lint.yml)                                                         | Markdown lint                                                     |
| [opengrep.yml](.github/workflows/opengrep.yml)                                                                   | Opengrep scan                                                     |
| [osv-scanner.yml](.github/workflows/osv-scanner.yml)                                                             | OSV-Scanner scan                                                  |
| [owasp-dep-scan.yml](.github/workflows/owasp-dep-scan.yml)                                                       | OWASP dep-scan                                                    |
| [owasp-zap.yml](.github/workflows/owasp-zap.yml)                                                                 | Web DAST scan                                                     |
| [python-package-format-and-pr.yml](.github/workflows/python-package-format-and-pr.yml)                           | Formatting for Python                                             |
| [python-package-lint-and-scan.yml](.github/workflows/python-package-lint-and-scan.yml)                           | Python lint and security scan                                     |
| [python-package-mkdocs-gh-deploy.yml](.github/workflows/python-package-mkdocs-gh-deploy.yml)                     | MkDocs documentation build and deployment                         |
| [python-package-release-on-pypi-and-github.yml](.github/workflows/python-package-release-on-pypi-and-github.yml) | Python package release on PyPI and GitHub                         |
| [python-package-test.yml](.github/workflows/python-package-test.yml)                                             | Python package tests                                              |
| [python-pyinstaller.yml](.github/workflows/python-pyinstaller.yml)                                               | PyInstaller build                                                 |
| [r-package-format-and-pr.yml](.github/workflows/r-package-format-and-pr.yml)                                     | Formatting for R                                                  |
| [r-package-lint.yml](.github/workflows/r-package-lint.yml)                                                       | R lint                                                            |
| [renovate.yml](.github/workflows/renovate.yml)                                                                   | Renovate pull request                                             |
| [scorecard.yml](.github/workflows/scorecard.yml)                                                                 | OpenSSF Scorecard assessment                                      |
| [security-audit.yml](.github/workflows/security-audit.yml)                                                       | Deep security audit                                               |
| [security-pr.yml](.github/workflows/security-pr.yml)                                                             | Security PR checks                                                |
| [semgrep.yml](.github/workflows/semgrep.yml)                                                                     | Semgrep scan                                                      |
| [shell-lint.yml](.github/workflows/shell-lint.yml)                                                               | Shell lint                                                        |
| [sonarqube.yml](.github/workflows/sonarqube.yml)                                                                 | SonarQube scan                                                    |
| [source-security-scan.yml](.github/workflows/source-security-scan.yml)                                           | Source security scan                                              |
| [syft-grype-scan.yml](.github/workflows/syft-grype-scan.yml)                                                     | SBOM generation and Grype scan                                    |
| [terraform-deploy-to-aws.yml](.github/workflows/terraform-deploy-to-aws.yml)                                     | Deployment of AWS resources using Terraform                       |
| [terraform-format-and-pr.yml](.github/workflows/terraform-format-and-pr.yml)                                     | Formatting for Terraform                                          |
| [terraform-lint-and-scan.yml](.github/workflows/terraform-lint-and-scan.yml)                                     | Terraform lint and security scan                                  |
| [terraform-lock-files-upgrade.yml](.github/workflows/terraform-lock-files-upgrade.yml)                           | Upgrade of Terraform lock files                                   |
| [terragrunt-aws-switch-resources.yml](.github/workflows/terragrunt-aws-switch-resources.yml)                     | Terragrunt AWS resource operation switch                          |
| [toml-lint.yml](.github/workflows/toml-lint.yml)                                                                 | TOML lint                                                         |
| [trivy.yml](.github/workflows/trivy.yml)                                                                         | Trivy scan and dependency submission                              |
| [trufflehog.yml](.github/workflows/trufflehog.yml)                                                               | Git history secret scan                                           |
| [typescript-package-format-and-pr.yml](.github/workflows/typescript-package-format-and-pr.yml)                   | Formatting for TypeScript                                         |
| [typescript-package-lint-and-scan.yml](.github/workflows/typescript-package-lint-and-scan.yml)                   | TypeScript lint and security scan                                 |
| [typescript-package-script.yml](.github/workflows/typescript-package-script.yml)                                 | Package script run for a TypeScript project                       |
| [web-api-monitoring-with-slack.yml](.github/workflows/web-api-monitoring-with-slack.yml)                         | Synthetic web API monitoring with Slack notification              |
| [yaml-lint.yml](.github/workflows/yaml-lint.yml)                                                                 | YAML lint                                                         |

## Security Workflows

| Use case                       | Workflow                 | Checks                                                                                |
| ------------------------------ | ------------------------ | ------------------------------------------------------------------------------------- |
| Pull requests                  | `security-pr.yml`        | OSV-Scanner, Trivy, Semgrep, TruffleHog commit range                                  |
| Scheduled/manual audits        | `security-audit.yml`     | Source scan, Git history, CodeQL, Scorecard; optional Joern                           |
| Container releases             | `container-security.yml` | Trivy, optional Syft + Grype / OSV-Scanner / OWASP dep-scan, then Cosign verification |
| Trusted source depth scan      | `owasp-dep-scan.yml`     | OWASP dep-scan reachability and VDR/CSAF (opt-in)                                     |
| Authorized staging/API testing | `owasp-zap.yml`          | OWASP ZAP                                                                             |
| Repository security baseline   | `gh-secure.yml`          | `gh secure` features + default `GITHUB_TOKEN` permissions                             |

PR checks need `contents: read`. Audits reject PR events and fail fast; set `codeql-languages` and grant `contents: read`, `actions: read`, and `security-events: write` for the default jobs. Enable Joern with `use-joern: true`.

`gh-secure.yml` runs GitHub Security Lab's pinned `gh secure status` to report repository security settings and the repository's default `GITHUB_TOKEN` workflow permissions (read-only; the run fails unless `default_workflow_permissions` is `read` and `can_approve_pull_request_reviews` is `false`). Inputs are optional (`repository`, `runs-on`); `secrets.GH_TOKEN` with repository administration read access is required, because `GITHUB_TOKEN` cannot read the administration endpoints and the run fails without it. It can also be run manually (`workflow_dispatch`) with the same inputs; `repository` defaults to `null`, so manual runs target the executing repository unless `repository` is set.

Container verification needs digest-pinned `image-refs-json` and either `certificate-identity` or `certificate-identity-regexp`. For scans without signature verification, set `verify-signatures: false`. Images signed by `docker-build-and-push.yml` match the `certificate-identity-regexp` `^https://github\.com/dceoy/gha-for-devops/\.github/workflows/docker-build-and-push\.yml@(refs/.+|[0-9a-f]{40})$`. Use ZAP only for explicitly authorized non-production targets.

Language lint workflows share `source-security-scan.yml`, which delegates to standalone reusable workflows (`osv-scanner.yml`, `semgrep.yml`, `opengrep.yml`, `sonarqube.yml`, `trivy.yml`, `syft-grype-scan.yml`, `owasp-dep-scan.yml`, and `checkov.yml`). Trivy runs once per target and converts its JSON into reports and optional dependency snapshots. Summaries omit secret values; full reports may contain sensitive matches, so upload them only when needed with `trivy-report-artifact-name`.

`docker-lint-and-scan.yml`, `terraform-lint-and-scan.yml`, and `source-security-scan.yml` run their scans with read-only `contents` permission at both the workflow and job level. To publish dependencies, call `trivy.yml` directly and grant `contents: write` to that caller job. Set `use-trivy: false` on `docker-lint-and-scan.yml` when invoking `trivy.yml` separately to avoid duplicate scans.

`source-security-scan.yml` runs every SAST scanner by default: Semgrep, Opengrep, and SonarQube. Turn each one off with `use-semgrep: false`, `use-opengrep: false`, or `use-sonarqube: false`. Semgrep and Opengrep scan the repository root unless `semgrep-working-directory` and `opengrep-working-directory` are set. The language lint workflows run Semgrep by default and keep Opengrep and SonarQube off, so a repository that calls several of them does not repeat scans; opt in with `use-opengrep: true` (limited to the same file types as Semgrep) or `use-sonarqube: true` (the whole package path, always on the temporary local server described below). `security-pr.yml` and `security-audit.yml` run Semgrep by default with optional Opengrep. To run all three with every setting, call `source-security-scan.yml` once per repository. `opengrep.yml` and `sonarqube.yml` can also be called directly.

Opengrep fails on any finding and uses the Semgrep Registry `p/default` rules unless `opengrep-config` lists other rule sources, one per line.

SonarQube has two modes:

- **With the `SONAR_TOKEN` secret**, it targets SonarQube Cloud by default; for SonarQube Server, set `sonarqube-host-url` and, when needed, `sonarqube-runs-on` and the `SONAR_ROOT_CERT` secret. Set the project with `sonarqube-project-key` and `sonarqube-organization` (Cloud only), or with `sonar-project.properties` in `package-path`.
- **Without `SONAR_TOKEN`**, it starts a digest-pinned SonarQube Community Build container on the runner, scans with a token generated there, lists the findings in the job log and summary, and removes the server. Any security finding fails the scan unless `sonarqube-wait-for-quality-gate: false`; reliability and maintainability findings are only listed. Suppress false positives with `NOSONAR` comments or `sonar.issue.ignore.multicriteria`. The runner needs Docker, and no history, new-code quality gate, pull request decoration, or commercial-edition rules such as taint analysis are available. The scan fails if `sonarqube-host-url` or `sonarqube-organization` is set without the secret, as on fork pull requests.

OWASP dep-scan (`owasp-dep-scan.yml`, also opt-in via `source-security-scan.yml` and `container-security.yml` with `use-owasp-dep-scan: true`) is an **experimental, opt-in** depth scan, separate from the standard OSV-Scanner/Trivy/Grype pipelines. It runs the digest-pinned official container with read-only source or saved-image input, disables cdxgen dependency installation, and uploads raw VDR/CSAF/reachability evidence as a run artifact (7-day retention). dep-scan/cdxgen may still invoke project tooling; **only run it on trusted default-branch pushes, schedules, or manually dispatched refs**, never untrusted PRs. No GitHub Code Scanning upload or paid Advanced Security feature is required.

The OWASP image is intentionally pinned **by digest only** to the v6 CLI (no mutable `master` tag or automatic digest update); the workflow checks v6 CLI compatibility at runtime. Move to v7 only with the corresponding command-line changes and a representative end-to-end scan.

```yaml
jobs:
  owasp-dep-scan:
    uses: dceoy/gha-for-devops/.github/workflows/owasp-dep-scan.yml@<pinned-ref>
    permissions:
      contents: read
    with:
      package-path: .
```

### Dependency Graph

Use `trivy.yml` to scan and publish dependencies:

```yaml
jobs:
  dependencies:
    uses: dceoy/gha-for-devops/.github/workflows/trivy.yml@<pinned-ref>
    permissions:
      contents: write
    with:
      scan-ref: .
      submit-dependencies: true
      snapshot-correlator: source-root
```

Publication is opt-in and limited to default-branch `push`, `schedule`, or `workflow_dispatch` events. Scan jobs use `contents: read`; publication requires the caller to grant `contents: write`. Keep a distinct, stable correlator for each inventory.

When a scan finds no resolved package URLs, the workflow skips submission so an empty inventory does not replace the repository's existing dependency graph.

Docker build, multi-target, and Bake workflows reuse their postbuild scan for publication. Set `submit-dependencies: true` and `push: true`; grant `contents: write` and `packages: read` for GHCR, and pass `DOCKER_TOKEN` for registry access. Avoid submitting the same inventory twice.

## Local QA

Install the tools in `mise.toml`, then run:

```sh
uv sync --locked
pnpm install --frozen-lockfile
pnpm qa
```

QA uses committed lockfiles and a one-day dependency release cooldown. See [osv-scanner.toml](osv-scanner.toml) for the temporary Checkov/ecdsa vulnerability assessment, guarded scope, and expiration.

## License

[MIT License](LICENSE)

Copyright (c) 2024 Daichi Narushima
