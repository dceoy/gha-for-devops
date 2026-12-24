#!/usr/bin/env bats
# shellcheck disable=SC2016,SC2030,SC2031

bats_require_minimum_version 1.5.0

setup() {
  REPO_ROOT="$(git -C "$BATS_TEST_DIRNAME" rev-parse --show-toplevel)"
  TRIVY="$REPO_ROOT/.github/workflows/trivy.yml"
  SCA="$REPO_ROOT/.github/workflows/sca-scan.yml"
  CONTAINER="$REPO_ROOT/.github/workflows/container-security.yml"
  PUBLISH_SCRIPT="$BATS_TEST_TMPDIR/publish.sh"
  yq -r '.jobs."trivy-submit".steps[] | select(.name == "Validate and publish dependency snapshot") | .run' "$TRIVY" > "$PUBLISH_SCRIPT"
  export GITHUB_STEP_SUMMARY="$BATS_TEST_TMPDIR/summary"
}

prepare_conversion_config() {
  mkdir -p "$BATS_TEST_TMPDIR/ci"
  printf 'severity: [CRITICAL]\nexit-code: 23\n' > "$BATS_TEST_TMPDIR/trivy.yaml"
  printf 'severity: [CRITICAL]\nexit-code: 23\nignorefile: ci/strict.ignore\n' > "$BATS_TEST_TMPDIR/ci/trivy.yaml"
  touch "$BATS_TEST_TMPDIR/ci/strict.ignore"
  printf 'CVE-2026-1234\n' > "$BATS_TEST_TMPDIR/.trivyignore"
}

use_conversion_config() {
  local config
  config="$(STEP_NAME="$1" yq -r '.jobs."trivy-scan".steps[] | select(.name == strenv(STEP_NAME)) | .env.TRIVY_CONFIG // ""' "$TRIVY")"
  export TRIVY_CONFIG="${config//'${{ inputs.trivy-config }}'/$BATS_TEST_TMPDIR/ci/trivy.yaml}"
}

@test "Trivy scan runs each category once and converts reports" {
  [ "$(yq -r '[.jobs."trivy-scan".steps[] | select(.uses | contains("aquasecurity/trivy-action@"))] | length' "$TRIVY")" = 1 ]
  [ "$(yq -r '.jobs."trivy-scan".steps[] | select(.name == "Scan once with all requested scanners") | .with.format' "$TRIVY")" = json ]
  [ "$(yq -r '.jobs."trivy-scan".steps[] | select(.name == "Scan once with all requested scanners") | .with."list-all-pkgs"' "$TRIVY")" = true ]
  [ "$(yq -r '.on.workflow_call.inputs."trivy-scanners".default' "$TRIVY")" = 'vuln,secret,misconfig' ]
  grep -Fq 'trivy convert --format github' "$TRIVY"
  grep -Fq 'trivy convert --scanners "${TRIVY_SCANNERS}" --format "${REPORT_FORMAT}"' "$TRIVY"
}

@test "Only the integrated publisher is writable and gated to trusted events" {
  [ "$(yq -r '.jobs."trivy-scan".permissions.contents' "$TRIVY")" = read ]
  [ "$(yq -r '.jobs."trivy-submit".permissions.contents' "$TRIVY")" = null ]
  [ "$(yq -r '.jobs."trivy-scan".permissions.contents' "$TRIVY")" = read ]
  [ "$(yq -r '.permissions | length' "$SCA")" = 0 ]
  for job in osv-scanner-scan trivy-scan syft-grype-scan owasp-dep-scan; do
    [ "$(JOB="${job}" yq -r '.jobs[strenv(JOB)].permissions.contents' "$SCA")" = read ]
  done
  [ "$(yq -r '.jobs."trivy-scan".permissions.contents' "$SCA")" = read ]
  [ "$(yq -r '.on.workflow_call.inputs."submit-dependencies"' "$SCA")" = null ]
  [ "$(yq -r '.on.workflow_call.inputs."snapshot-correlator"' "$SCA")" = null ]
  [ "$(yq -r '.jobs."trivy-scan".with."submit-dependencies"' "$SCA")" = null ]
  [ "$(yq -r '.jobs."trivy-scan".with."snapshot-correlator"' "$SCA")" = null ]
  local docker_workflow="$REPO_ROOT/.github/workflows/docker-lint-and-scan.yml"
  [ "$(yq -r '.on.workflow_call.inputs."use-trivy".default' "$docker_workflow")" = true ]
  [ "$(yq -r '.jobs."sca-scan".with."use-trivy"' "$docker_workflow")" = '${{ inputs.use-trivy }}' ]
  for workflow in docker-lint-and-scan terraform-lint-and-scan; do
    file="$REPO_ROOT/.github/workflows/${workflow}.yml"
    [ "$(yq -r '.permissions | length' "$file")" = 0 ]
    [ "$(yq -r '.jobs.* | select(has("runs-on")).permissions.contents' "$file")" = read ]
    [ "$(yq -r '.jobs.* | select(has("uses")).permissions.contents' "$file" | sort -u)" = read ]
    [ "$(yq -r '.on.workflow_call.inputs."submit-dependencies"' "$file")" = null ]
    [ "$(yq -r '.on.workflow_call.inputs."snapshot-correlator"' "$file")" = null ]
    [ "$(yq -r '.jobs.* | select(has("uses")).with."submit-dependencies"' "$file" | sort -u)" = null ]
    [ "$(yq -r '.jobs.* | select(has("uses")).with."snapshot-correlator"' "$file" | sort -u)" = null ]
  done
  [ "$(yq -r '.permissions | length' "$CONTAINER")" = 0 ]
  [ "$(yq -r '.jobs."trivy-scan".permissions | keys | join(",")' "$CONTAINER")" = contents ]
  [ "$(yq -r '.jobs."trivy-scan".uses' "$SCA")" = '$/.github/workflows/trivy.yml' ]
  [ "$(yq -r '.jobs."trivy-scan".uses' "$CONTAINER")" = '$/.github/workflows/trivy.yml' ]
  [ ! -e "$REPO_ROOT/.github/workflows/dependency-submission.yml" ]
  local cond
  cond="$(yq -r '.jobs."trivy-submit".if' "$TRIVY")"
  [[ "$cond" == *"inputs.submit-dependencies"* ]]
  [[ "$cond" == *"github.event_name == 'push'"* ]]
  [[ "$cond" == *"github.event_name == 'schedule'"* ]]
  [[ "$cond" == *"github.event_name == 'workflow_dispatch'"* ]]
  [[ "$cond" == *"github.event.repository.default_branch"* ]]
}

@test "Publisher validates snapshots and propagates HTTP errors" {
  mkdir -p "$BATS_TEST_TMPDIR/bin"
  cat > "$BATS_TEST_TMPDIR/bin/curl" << 'SH'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$CURL_ARGS"
exit "$CURL_STATUS"
SH
  chmod +x "$BATS_TEST_TMPDIR/bin/curl"
  export PATH="$BATS_TEST_TMPDIR/bin:$PATH"
  export CURL_ARGS="$BATS_TEST_TMPDIR/curl-args"
  export SNAPSHOT="$BATS_TEST_TMPDIR/snapshot.json"
  printf '%s\n' '{"version":0,"detector":{"name":"trivy"},"job":{"correlator":"stable-image-target"},"manifests":{"package-lock.json":{"resolved":{"lodash":{"package_url":"pkg:npm/lodash@4.17.20"}}}}}' > "$SNAPSHOT"
  local code
  for code in 0 22 7; do
    : > "$GITHUB_STEP_SUMMARY"
    run env CURL_STATUS="$code" GH_TOKEN=test-token GITHUB_API_URL=https://api.github.com GITHUB_REPOSITORY=owner/repo bash -euo pipefail "$PUBLISH_SCRIPT"
    [ "$status" -eq "$code" ]
    grep -Fxq -- '--fail-with-body' "$CURL_ARGS"
    grep -Fxq -- '--data-binary' "$CURL_ARGS"
    grep -Fxq -- "@$SNAPSHOT" "$CURL_ARGS"
    grep -Fxq -- 'Authorization: Bearer test-token' "$CURL_ARGS"
  done
  printf '%s\n' '{"version":0,"detector":{"name":"trivy"},"job":{"correlator":""},"manifests":{}}' > "$SNAPSHOT"
  rm -f "$CURL_ARGS"
  run env CURL_STATUS=0 GH_TOKEN=test-token GITHUB_API_URL=https://api.github.com GITHUB_REPOSITORY=owner/repo bash -euo pipefail "$PUBLISH_SCRIPT"
  [ "$status" -ne 0 ]
  [ ! -e "$CURL_ARGS" ]
}

@test "Stable correlator is injected into each converted snapshot" {
  [ "$(yq -r '.jobs."trivy-prepare".steps[] | select(.id == "targets") | .env.CORRELATOR' "$TRIVY")" = '${{ inputs.snapshot-correlator }}' ]
  grep -Fq 'jq -e --arg correlator "${SNAPSHOT_CORRELATOR}"' "$TRIVY"
  grep -Fq '.job.correlator = $correlator' "$TRIVY"
}

@test "Conversions retain requested findings despite repository severity and exit settings" {
  export RAW_REPORT="$BATS_TEST_TMPDIR/trivy.json"
  export REPORT="$BATS_TEST_TMPDIR/report"
  export SNAPSHOT="$BATS_TEST_TMPDIR/snapshot.json"
  export SNAPSHOT_CORRELATOR=source-root
  export TRIVY_SCANNERS=vuln TRIVY_SEVERITY=HIGH,CRITICAL
  cat > "$RAW_REPORT" << 'JSON'
{"SchemaVersion":2,"ArtifactName":"fixture","ArtifactType":"filesystem","Results":[{"Target":"package-lock.json","Class":"lang-pkgs","Type":"npm","Packages":[{"ID":"lodash@4.17.20","Name":"lodash","Version":"4.17.20"}],"Vulnerabilities":[{"VulnerabilityID":"CVE-2026-1234","PkgName":"lodash","PkgID":"lodash@4.17.20","InstalledVersion":"4.17.20","FixedVersion":"4.17.21","Severity":"HIGH","Title":"fixture vulnerability"}]}]}
JSON
  prepare_conversion_config
  yq -r '.jobs."trivy-scan".steps[] | select(.name == "Convert report from JSON") | .run' "$TRIVY" > "$BATS_TEST_TMPDIR/report.sh"
  yq -r '.jobs."trivy-scan".steps[] | select(.name == "Convert dependency snapshot without rescanning") | .run' "$TRIVY" > "$BATS_TEST_TMPDIR/snapshot.sh"
  cd "$BATS_TEST_TMPDIR"
  use_conversion_config "Convert report from JSON"
  local format
  for format in table sarif; do
    run env REPORT_FORMAT="$format" bash -euo pipefail "$BATS_TEST_TMPDIR/report.sh"
    [ "$status" -eq 0 ]
    grep -Fq CVE-2026-1234 "$REPORT"
  done
  use_conversion_config "Convert dependency snapshot without rescanning"
  [ -n "$TRIVY_CONFIG" ]
  run bash -euo pipefail "$BATS_TEST_TMPDIR/snapshot.sh"
  [ "$status" -eq 0 ]
  [ "$(jq -r '.job.correlator' "$SNAPSHOT")" = source-root ]
  [ "$(jq -r '.manifests["package-lock.json"].resolved.lodash.package_url' "$SNAPSHOT")" = pkg:npm/lodash@4.17.20 ]
}

@test "Findings enforcement honors requested severity and exit code over repository config" {
  export RAW_REPORT="$BATS_TEST_TMPDIR/trivy.json"
  export TRIVY_SCANNERS=vuln TRIVY_SEVERITY=HIGH,CRITICAL
  printf '%s\n' '{"SchemaVersion":2,"ArtifactName":"fixture","ArtifactType":"filesystem","Results":[{"Target":"fixture","Class":"lang-pkgs","Type":"npm","Vulnerabilities":[{"VulnerabilityID":"CVE-2026-1234","PkgName":"lodash","InstalledVersion":"4.17.20","Severity":"HIGH"}]}]}' > "$RAW_REPORT"
  prepare_conversion_config
  yq -r '.jobs."trivy-scan".steps[] | select(.name == "Enforce findings policy") | .run' "$TRIVY" > "$BATS_TEST_TMPDIR/enforce.sh"
  cd "$BATS_TEST_TMPDIR"
  use_conversion_config "Enforce findings policy"
  local code
  for code in 0 7; do
    run env EXIT_CODE="$code" bash -euo pipefail "$BATS_TEST_TMPDIR/enforce.sh"
    [ "$status" -eq "$code" ]
  done
}

@test "Summaries remain actionable for failing scans with report artifacts omitted" {
  export RAW_REPORT="$BATS_TEST_TMPDIR/trivy.json" REPORT="$BATS_TEST_TMPDIR/report"
  export TRIVY_SCANNERS=vuln,secret,misconfig TRIVY_SEVERITY=HIGH,CRITICAL
  cat > "$RAW_REPORT" << 'JSON'
{"SchemaVersion":2,"ArtifactName":"fixture","ArtifactType":"filesystem","Results":[{"Target":"package-lock<script>.json","Class":"lang-pkgs","Type":"npm","Vulnerabilities":[{"VulnerabilityID":"CVE-2026-1234","PkgName":"lodash<&>","InstalledVersion":"4.17.20","Severity":"HIGH","Title":"SECRET_SENTINEL","Description":"SECRET_SENTINEL"}]},{"Target":"Dockerfile<script>","Class":"config","Type":"dockerfile","Misconfigurations":[{"ID":"DS002","AVDID":"AVD-DS-0002","Severity":"HIGH","Title":"SECRET_SENTINEL","Message":"SECRET_SENTINEL","CauseMetadata":{"StartLine":42,"EndLine":42}}]},{"Target":"secret.env","Class":"secret","Secrets":[{"RuleID":"generic-api-key","Severity":"HIGH","Title":"SECRET_SENTINEL","Match":"SECRET_SENTINEL","StartLine":1,"EndLine":1}]}]}
JSON
  yq -r '.jobs."trivy-scan".steps[] | select(.name == "Convert report from JSON") | .run' "$TRIVY" > "$BATS_TEST_TMPDIR/report.sh"
  yq -r '.jobs."trivy-scan".steps[] | select(.name == "Enforce findings policy") | .run' "$TRIVY" > "$BATS_TEST_TMPDIR/enforce.sh"
  [ "$(yq -r '.on.workflow_call.inputs."trivy-report-artifact-name".default' "$SCA")" = null ]
  [ "$(yq -r '.on.workflow_call.inputs."trivy-report-artifact-name".default' "$CONTAINER")" = null ]
  local format
  for format in table sarif; do
    echo "format: $format"
    : > "$GITHUB_STEP_SUMMARY"
    run env REPORT_FORMAT="$format" bash -euo pipefail "$BATS_TEST_TMPDIR/report.sh"
    [ "$status" -eq 0 ]
    run env EXIT_CODE=7 bash -euo pipefail "$BATS_TEST_TMPDIR/enforce.sh"
    [ "$status" -eq 7 ]
    grep -Fq CVE-2026-1234 "$GITHUB_STEP_SUMMARY"
    grep -Fq 'lodash&lt;&amp;&gt;' "$GITHUB_STEP_SUMMARY"
    grep -Fq 'package-lock&lt;script&gt;.json' "$GITHUB_STEP_SUMMARY"
    grep -Fq AVD-DS-0002 "$GITHUB_STEP_SUMMARY"
    grep -Fq 'Dockerfile&lt;script&gt;:42' "$GITHUB_STEP_SUMMARY"
    run ! grep -Fq '<script>' "$GITHUB_STEP_SUMMARY"
    run ! grep -Fq SECRET_SENTINEL "$GITHUB_STEP_SUMMARY"
  done
}

@test "Summary rows and untrusted metadata are bounded across finding categories" {
  export RAW_REPORT="$BATS_TEST_TMPDIR/trivy.json" REPORT="$BATS_TEST_TMPDIR/report"
  export TRIVY_SCANNERS=vuln,misconfig TRIVY_SEVERITY=HIGH,CRITICAL
  jq -n '{SchemaVersion:2,ArtifactName:"fixture",ArtifactType:"filesystem",Results:[
    {Target:("p" * 600),Class:"lang-pkgs",Type:"npm",Vulnerabilities:[range(99) | {VulnerabilityID:("CVE-" + tostring),PkgName:("x" * 300),InstalledVersion:"1.0",Severity:"HIGH"}]},
    {Target:"Dockerfile",Class:"config",Type:"dockerfile",Misconfigurations:[{ID:"DS002",AVDID:"AVD-DS-0002",Severity:"HIGH"},{ID:"DS003",AVDID:"AVD-DS-0003",Severity:"HIGH"}]}]}' > "$RAW_REPORT"
  yq -r '.jobs."trivy-scan".steps[] | select(.name == "Convert report from JSON") | .run' "$TRIVY" > "$BATS_TEST_TMPDIR/report.sh"
  run env REPORT_FORMAT=table bash -euo pipefail "$BATS_TEST_TMPDIR/report.sh"
  [ "$status" -eq 0 ]
  [ "$(grep -c '<tr><td>' "$GITHUB_STEP_SUMMARY")" -eq 100 ]
  grep -Fq AVD-DS-0002 "$GITHUB_STEP_SUMMARY"
  run ! grep -Fq AVD-DS-0003 "$GITHUB_STEP_SUMMARY"
  run ! grep -Eq 'x{257}|p{513}' "$GITHUB_STEP_SUMMARY"
}

@test "Table summary omits matching secret values" {
  local script
  script="$BATS_TEST_TMPDIR/report.sh"
  yq -r '.jobs."trivy-scan".steps[] | select(.name == "Convert report from JSON") | .run' "$TRIVY" > "$script"
  export TRIVY_SEVERITY=HIGH,CRITICAL TRIVY_SCANNERS=vuln,secret,misconfig REPORT_FORMAT=table RAW_REPORT="$BATS_TEST_TMPDIR/trivy.json" REPORT="$BATS_TEST_TMPDIR/report.txt"
  printf '%s\n' '{"Results":[{"Target":"SECRET_PATH","Secrets":[{"Title":"SECRET_SENTINEL"}],"Vulnerabilities":[{"VulnerabilityID":"CVE-1"}]}]}' > "$RAW_REPORT"
  mkdir -p "$BATS_TEST_TMPDIR/bin"
  cat > "$BATS_TEST_TMPDIR/bin/trivy" << 'SH'
#!/usr/bin/env bash
printf '%s\n' SECRET_SENTINEL > "$REPORT"
SH
  chmod +x "$BATS_TEST_TMPDIR/bin/trivy"
  export PATH="$BATS_TEST_TMPDIR/bin:$PATH"
  run bash -euo pipefail "$script"
  [ "$status" -eq 0 ]
  grep -Fq 'Vulnerabilities: 1' "$GITHUB_STEP_SUMMARY"
  grep -Fq 'Secrets: 1' "$GITHUB_STEP_SUMMARY"
  run ! grep -Fq SECRET_SENTINEL "$GITHUB_STEP_SUMMARY"
}

@test "Security PR history uses full mode for branch-creation pushes" {
  # shellcheck disable=SC2016
  [ "$(yq -r '.jobs."git-secret-scan".with."scan-mode"' "${REPO_ROOT}/.github/workflows/security-pr.yml")" = '${{ github.event_name == '\''push'\'' && github.event.created && '\''full'\'' || '\''range'\'' }}' ]
  yq -r '.jobs."git-secret-scan".steps[] | select(.id == "range") | .run' "${REPO_ROOT}/.github/workflows/trufflehog.yml" > "${BATS_TEST_TMPDIR}/range.sh"
  cd "${REPO_ROOT}"
  run env SCAN_MODE=full BASE_INPUT= PR_BASE= PUSH_BEFORE=0000000000000000000000000000000000000000 GITHUB_OUTPUT="${BATS_TEST_TMPDIR}/range-output" bash -euo pipefail "${BATS_TEST_TMPDIR}/range.sh"
  [ "${status}" -eq 0 ]
  grep -Fxq 'skip=false' "${BATS_TEST_TMPDIR}/range-output"
}

@test "Security wrappers align source-scan inputs and fail fast on disallowed events" {
  local wrapper file job input
  for wrapper in security-pr security-audit; do
    file="${REPO_ROOT}/.github/workflows/${wrapper}.yml"
    [ "$(yq -r '.jobs."validate-event".permissions | length' "${file}")" = 0 ]
    for input in package-path use-osv-scanner use-trivy trivy-report-artifact-name; do
      [ "$(INPUT="${input}" yq -r '.jobs."sca-scan".with[strenv(INPUT)]' "${file}")" = "\${{ inputs.${input} }}" ]
    done
    [ "$(yq -r '.jobs."sca-scan".needs' "${file}")" = validate-event ]
    [ "$(yq -r '.jobs."sca-scan".if' "${file}")" = 'inputs.use-osv-scanner || inputs.use-trivy' ]
    [ "$(yq -r '.on.workflow_call.inputs."use-semgrep".default' "${file}")" = true ]
    [ "$(yq -r '.on.workflow_call.inputs."use-opengrep".default' "${file}")" = false ]
  done

  local pr_file="${REPO_ROOT}/.github/workflows/security-pr.yml"
  [ "$(yq -r '.jobs."validate-event".steps[0].if' "${pr_file}")" = "github.event_name == 'pull_request_target'" ]
  [ "$(yq -r '.jobs."git-secret-scan".needs' "${pr_file}")" = validate-event ]
  [ "$(yq -r '.jobs."sast-scan".needs' "${pr_file}")" = validate-event ]
  [ "$(yq -r '.jobs."sast-scan".if' "${pr_file}")" = 'inputs.use-semgrep || inputs.use-opengrep' ]
  for input in package-path use-semgrep use-opengrep sast-fail-on; do
    [ "$(INPUT="${input}" yq -r '.jobs."sast-scan".with[strenv(INPUT)]' "${pr_file}")" = "\${{ inputs.${input} }}" ]
  done
  [ "$(yq -r '.jobs."git-secret-scan".if' "${pr_file}")" = "inputs.use-git-history && (github.event_name == 'pull_request' || github.event_name == 'push')" ]

  local audit_file="${REPO_ROOT}/.github/workflows/security-audit.yml"
  [ "$(yq -r '.jobs."validate-event".steps[0].if' "${audit_file}")" = "github.event_name == 'pull_request' || github.event_name == 'pull_request_target'" ]
  for job in sca-scan semgrep-scan opengrep-scan git-secret-scan github-codeql-analysis joern-scan scorecard-assessment; do
    [ "$(JOB="${job}" yq -r '.jobs[strenv(JOB)].needs' "${audit_file}")" = validate-event ]
  done
  for input in use-osv-scanner use-trivy use-semgrep; do
    [ "$(INPUT="${input}" yq -r '.on.workflow_call.inputs[strenv(INPUT)].default' "${audit_file}")" = true ]
  done
  for job in semgrep opengrep; do
    [ "$(JOB="${job}-scan" yq -r '.jobs[strenv(JOB)].if' "${audit_file}")" = "inputs.use-${job}" ]
    [ "$(JOB="${job}-scan" yq -r '.jobs[strenv(JOB)].with."working-directory"' "${audit_file}")" = "\${{ inputs.package-path }}" ]
    [ "$(JOB="${job}-scan" yq -r '.jobs[strenv(JOB)].with."fail-on"' "${audit_file}")" = "\${{ inputs.sast-fail-on }}" ]
  done
  [ "$(yq -r '.jobs."git-secret-scan".if' "${audit_file}")" = 'inputs.use-git-history' ]
  [ "$(yq -r '.jobs."github-codeql-analysis".if' "${audit_file}")" = 'inputs.use-codeql' ]
  [ "$(yq -r '.jobs."joern-scan".if' "${audit_file}")" = 'inputs.use-joern' ]
  [ "$(yq -r '.jobs."scorecard-assessment".if' "${audit_file}")" = 'inputs.use-scorecard' ]

  local pr_guard audit_guard
  pr_guard="$(yq -r '.jobs."validate-event".steps[0].run' "${pr_file}")"
  audit_guard="$(yq -r '.jobs."validate-event".steps[0].run' "${audit_file}")"
  run bash -euo pipefail -c "${pr_guard}"
  [ "${status}" -eq 1 ]
  run bash -euo pipefail -c "${audit_guard}"
  [ "${status}" -eq 1 ]
}
