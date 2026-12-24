#!/usr/bin/env bats

bats_require_minimum_version 1.5.0

setup() {
  REPO_ROOT="$(git -C "${BATS_TEST_DIRNAME}" rev-parse --show-toplevel)"
  WORKFLOW="${REPO_ROOT}/.github/workflows/sonarqube.yml"
  SCRIPT="${BATS_TEST_TMPDIR}/validate.sh"
  yq -r '.jobs."sonarqube-scan".steps[] | select(.name == "Validate SonarQube configuration") | .run' "${WORKFLOW}" > "${SCRIPT}"
}

run_validation() {
  export GITHUB_OUTPUT="${BATS_TEST_TMPDIR}/output"
  : > "${GITHUB_OUTPUT}"
  run env SONAR_TOKEN=dummy SONAR_HOST_URL= SONAR_ORGANIZATION= SONAR_PROJECT_KEY= \
    "$@" bash -euo pipefail "${SCRIPT}"
}

@test "SonarQube accepts Cloud, Server, and properties-file configurations" {
  run_validation
  [ "${status}" -eq 0 ]
  grep -Fxq 'local-server=false' "${GITHUB_OUTPUT}"
  run_validation SONAR_HOST_URL=https://sonarcloud.io
  [ "${status}" -eq 0 ]
  run_validation SONAR_ORGANIZATION=my-org SONAR_PROJECT_KEY=my-org_my.project:main
  [ "${status}" -eq 0 ]
  run_validation SONAR_HOST_URL=http://sonarqube.internal:9000/sonar SONAR_PROJECT_KEY=my-project
  [ "${status}" -eq 0 ]
}

@test "SonarQube uses the temporary local server only without a token, host URL, and organization" {
  run_validation SONAR_TOKEN= SONAR_PROJECT_KEY=my-project
  [ "${status}" -eq 0 ]
  [[ "${output}" == '::notice::secrets.SONAR_TOKEN is not set'* ]]
  grep -Fxq 'local-server=true' "${GITHUB_OUTPUT}"
  for assignment in SONAR_HOST_URL=https://sonarcloud.io SONAR_ORGANIZATION=my-org; do
    run_validation SONAR_TOKEN= "${assignment}"
    [ "${status}" -eq 1 ]
    [[ "${output}" == '::error::secrets.SONAR_TOKEN is required when host-url'* ]]
    [ ! -s "${GITHUB_OUTPUT}" ]
  done
}

@test "SonarQube rejects malformed configuration" {
  local assignment message
  while IFS='|' read -r assignment message; do
    run_validation "${assignment}"
    [ "${status}" -eq 1 ]
    [[ "${output}" == "::error::${message}"* ]]
  done << 'CASES'
SONAR_HOST_URL=sonarqube.example.com|host-url (sonarqube-host-url)
SONAR_ORGANIZATION=org -Dsonar.host.url=https://example.com|organization (sonarqube-organization)
SONAR_PROJECT_KEY=key -Dsonar.host.url=https://example.com|project-key (sonarqube-project-key)
CASES
}

@test "SonarQube validates configuration before checkout and pins the official action" {
  [ "$(yq -r '.jobs."sonarqube-scan".steps[0].name' "${WORKFLOW}")" = "Validate SonarQube configuration" ]
  [ "$(yq -r '.jobs."sonarqube-scan".steps[1].with."fetch-depth"' "${WORKFLOW}")" = 0 ]
  [ "$(yq -r '.jobs."sonarqube-scan".steps[1].with."persist-credentials"' "${WORKFLOW}")" = false ]
  [[ "$(yq -r '.jobs."sonarqube-scan".steps[] | select(.name == "Run SonarQube scan") | .uses' "${WORKFLOW}")" =~ ^SonarSource/sonarqube-scan-action@[a-f0-9]{40}$ ]]
}

@test "SonarQube scans keep the caller token and host unless the local server runs" {
  local step='.jobs."sonarqube-scan".steps[] | select(.name == "Run SonarQube scan")'
  local args
  # shellcheck disable=SC2016
  [ "$(yq -r "${step} | .env.SONAR_TOKEN" "${WORKFLOW}")" = '${{ steps.local-server.outputs.token || secrets.SONAR_TOKEN }}' ]
  # shellcheck disable=SC2016
  [ "$(yq -r "${step} | .env.SONAR_HOST_URL" "${WORKFLOW}")" = '${{ steps.local-server.outputs.url || inputs.host-url || '\''https://sonarcloud.io'\'' }}' ]
  args="$(yq -r "${step} | .with.args" "${WORKFLOW}")"
  # The last definition of a property wins, so local overrides must follow caller arguments.
  # shellcheck disable=SC2016
  [[ "${args}" == *'${{ inputs.args }}'*'-Dsonar.host.url={0} -Dsonar.projectKey={1}'*" || '' }}" ]]
}

@test "The temporary local server is digest-pinned, tracked by Renovate, loopback-only, and always removed" {
  local image manager start
  image="$(yq -r '.jobs."sonarqube-scan".env.SONARQUBE_IMAGE' "${WORKFLOW}")"
  [[ "${image}" =~ ^sonarqube:[0-9.]+-community@sha256:[a-f0-9]{64}$ ]]
  manager="$(jq -r '.customManagers[] | select(.description == "Update digest-pinned Docker image variables in GitHub Actions workflows") | .matchStrings[0]' "${REPO_ROOT}/.github/renovate.json")"
  jq -Rse --arg pattern "${manager}" '[capture($pattern; "g")] | map(select(.depName == "sonarqube")) | length == 1' "${WORKFLOW}"
  start="$(yq -r '.jobs."sonarqube-scan".steps[] | select(.id == "local-server") | .run' "${WORKFLOW}")"
  [[ "${start}" == *'--publish 127.0.0.1::9000'* ]]
  [ "$(yq -r '.jobs."sonarqube-scan".steps[-1].name' "${WORKFLOW}")" = 'Remove temporary local SonarQube server' ]
  [ "$(yq -r '.jobs."sonarqube-scan".steps[-1].if' "${WORKFLOW}")" = "always() && steps.local-server.outputs.container != ''" ]
}

run_report() {
  local script="${BATS_TEST_TMPDIR}/report.sh"
  mkdir -p "${BATS_TEST_TMPDIR}/bin"
  cat > "${BATS_TEST_TMPDIR}/bin/curl" << 'SH'
#!/usr/bin/env bash
case "${!#}" in
  */api/ce/component*) printf '{"queue":[],"current":{"status":"%s"}}' "${CE_STATUS:-SUCCESS}" ;;
  *impactSoftwareQualities=SECURITY*) cat "${SECURITY_RESPONSE}" ;;
  *) echo '{"paging":{"total":0},"issues":[]}' ;;
esac
SH
  chmod +x "${BATS_TEST_TMPDIR}/bin/curl"
  yq -r '.jobs."sonarqube-scan".steps[] | select(.name == "Report findings from the temporary local server") | .run' "${WORKFLOW}" > "${script}"
  export GITHUB_STEP_SUMMARY="${BATS_TEST_TMPDIR}/summary"
  : > "${GITHUB_STEP_SUMMARY}"
  run env "PATH=${BATS_TEST_TMPDIR}/bin:${PATH}" "RUNNER_TEMP=${BATS_TEST_TMPDIR}" SONAR_TOKEN=dummy \
    SONAR_HOST_URL=http://127.0.0.1:9000 LOCAL_PROJECT_KEY=local-scan FAIL_ON_SECURITY_FINDINGS=true \
    "SECURITY_RESPONSE=${BATS_TEST_TMPDIR}/security.json" "$@" bash -euo pipefail "${script}"
}

@test "Local server security findings are listed and fail the scan unless disabled" {
  cat > "${BATS_TEST_TMPDIR}/security.json" << 'JSON'
{"paging":{"total":1},"issues":[{"component":"local-scan:src/<b>.py","line":3,"rule":"python:S1","message":"bad\n::error::injected ##[error]x","impacts":[{"softwareQuality":"SECURITY","severity":"HIGH"}]}]}
JSON
  run_report
  [ "${status}" -eq 1 ]
  [[ "${output}" == *'HIGH python:S1 src/<b>.py:3 bad ::error::injected ## [error]x'* ]]
  [[ "${output}" == *'::error::SonarQube reported 1 security findings.'* ]]
  grep -Fxq -- '- SECURITY: 1' "${GITHUB_STEP_SUMMARY}"
  grep -Fq '<td>src/&lt;b&gt;.py:3</td>' "${GITHUB_STEP_SUMMARY}"
  run_report FAIL_ON_SECURITY_FINDINGS=false
  [ "${status}" -eq 0 ]
  [[ "${output}" == *'::warning::SonarQube reported 1 security findings.'* ]]
}

@test "Local server scans pass without security findings and fail on a failed analysis" {
  echo '{"paging":{"total":0},"issues":[]}' > "${BATS_TEST_TMPDIR}/security.json"
  run_report
  [ "${status}" -eq 0 ]
  run_report CE_STATUS=FAILED
  [ "${status}" -eq 1 ]
  [[ "${output}" == *'could not process the analysis (FAILED)'* ]]
}
