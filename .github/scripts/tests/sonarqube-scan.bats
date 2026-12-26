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

@test "SonarQube scans with the caller's token and host, or with the action's temporary server" {
  local token_scan='.jobs."sonarqube-scan".steps[] | select(.name == "Run SonarQube scan")'
  local local_scan='.jobs."sonarqube-scan".steps[] | select(.name == "Scan with a temporary local SonarQube server")'
  [ "$(yq -r "${token_scan} | .if" "${WORKFLOW}")" = "steps.config.outputs.local-server != 'true'" ]
  # shellcheck disable=SC2016
  [ "$(yq -r "${token_scan} | .env.SONAR_TOKEN" "${WORKFLOW}")" = '${{ secrets.SONAR_TOKEN }}' ]
  # shellcheck disable=SC2016
  [ "$(yq -r "${token_scan} | .env.SONAR_HOST_URL" "${WORKFLOW}")" = '${{ inputs.host-url || '\''https://sonarcloud.io'\'' }}' ]
  [ "$(yq -r "${local_scan} | .if" "${WORKFLOW}")" = "steps.config.outputs.local-server == 'true'" ]
  [ "$(yq -r "${local_scan} | .uses" "${WORKFLOW}")" = '$/.github/actions/sast' ]
  # shellcheck disable=SC2016
  [ "$(yq -o=json -I=0 "${local_scan} | .with" "${WORKFLOW}")" = '{"scanner":"sonarqube","path":"${{ inputs.package-path }}","includes":"${{ inputs.includes }}","args":"${{ inputs.args }}","fail-on":"${{ inputs.fail-on }}","report-to":"${{ inputs.report-to }}","scan-id":"${{ inputs.scan-id }}"}' ]
}
