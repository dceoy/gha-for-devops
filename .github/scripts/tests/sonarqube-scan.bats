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
  run env SONAR_TOKEN=dummy SONAR_HOST_URL= SONAR_ORGANIZATION= SONAR_PROJECT_KEY= INCLUDES= \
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
INCLUDES=*.py -Dsonar.host.url=https://example.com|includes contains
CASES
}

@test "SonarQube limits the scan to the included file name patterns" {
  run_validation
  grep -Fxq 'inclusions=' "${GITHUB_OUTPUT}"
  run_validation "INCLUDES=Dockerfile*"$'\n\n'"*.dockerfile"
  [ "${status}" -eq 0 ]
  grep -Fxq 'inclusions=-Dsonar.inclusions=**/Dockerfile*,**/*.dockerfile' "${GITHUB_OUTPUT}"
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
  cd "${REPO_ROOT}" || return
  run env "PATH=${BATS_TEST_TMPDIR}/bin:${PATH}" "RUNNER_TEMP=${BATS_TEST_TMPDIR}" SONAR_TOKEN=dummy \
    SONAR_HOST_URL=http://127.0.0.1:9000 LOCAL_PROJECT_KEY=local-scan FAIL_ON=error \
    "GITHUB_WORKSPACE=${REPO_ROOT}" PACKAGE_PATH=.github "RESULTS=${BATS_TEST_TMPDIR}/results.json" "GITHUB_OUTPUT=${BATS_TEST_TMPDIR}/output" \
    "SECURITY_RESPONSE=${BATS_TEST_TMPDIR}/security.json" "$@" bash -euo pipefail "${script}"
}

@test "Local server fails on high-severity security findings only, unless fail-on changes" {
  cat > "${BATS_TEST_TMPDIR}/security.json" << 'JSON'
{"paging":{"total":2},"issues":[
  {"component":"local-scan:src/<b>.py","line":3,"rule":"python:S1","message":"bad\n::error::injected ##[error]x","impacts":[{"softwareQuality":"SECURITY","severity":"BLOCKER"}]},
  {"component":"local-scan:a.py","rule":"python:S2","message":"meh","impacts":[{"softwareQuality":"RELIABILITY","severity":"HIGH"},{"softwareQuality":"SECURITY","severity":"MEDIUM"}]}]}
JSON
  run_report
  [ "${status}" -eq 1 ]
  [[ "${output}" == *'ERROR python:S1 .github/src/<b>.py:3 bad ::error::injected ## [error]x'* ]]
  [[ "${output}" == *'WARNING python:S2 .github/a.py:0 meh'* ]]
  [[ "${output}" == *"::error::1 findings reached the fail-on (sast-fail-on) severity 'error'."* ]]
  grep -Fxq 'SonarQube: 2 findings (ERROR 1, WARNING 1, INFO 0)' "${GITHUB_STEP_SUMMARY}"
  jq -e '.scanner == "SonarQube" and (.commit | length == 40) and .findings[1].line == null' "${BATS_TEST_TMPDIR}/results.json"
  run_report FAIL_ON=warning
  [[ "${output}" == *'::error::2 findings reached'* ]]
  run_report FAIL_ON=none
  [ "${status}" -eq 0 ]
  run_report FAIL_ON=high
  [ "${status}" -eq 1 ]
  [[ "${output}" == *'::error::fail-on (sast-fail-on) must be'* ]]
}

@test "Local server scans pass without security findings and fail on a failed analysis" {
  echo '{"paging":{"total":0},"issues":[]}' > "${BATS_TEST_TMPDIR}/security.json"
  run_report
  [ "${status}" -eq 0 ]
  grep -Fxq 'SonarQube: 0 findings' "${GITHUB_STEP_SUMMARY}"
  run_report CE_STATUS=FAILED
  [ "${status}" -eq 1 ]
  [[ "${output}" == *'could not process the analysis (FAILED)'* ]]
}
