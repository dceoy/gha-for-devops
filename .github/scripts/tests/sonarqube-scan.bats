#!/usr/bin/env bats

bats_require_minimum_version 1.5.0

setup() {
  REPO_ROOT="$(git -C "${BATS_TEST_DIRNAME}" rev-parse --show-toplevel)"
  WORKFLOW="${REPO_ROOT}/.github/workflows/sonarqube-scan.yml"
  SCRIPT="${BATS_TEST_TMPDIR}/validate.sh"
  yq -r '.jobs."sonarqube-scan".steps[] | select(.name == "Validate SonarQube configuration") | .run' "${WORKFLOW}" > "${SCRIPT}"
}

run_validation() {
  run env SONAR_TOKEN=dummy SONAR_HOST_URL=https://sonarcloud.io SONAR_ORGANIZATION= SONAR_PROJECT_KEY= \
    "$@" bash -euo pipefail "${SCRIPT}"
}

@test "SonarQube accepts Cloud, Server, and properties-file configurations" {
  run_validation
  [ "${status}" -eq 0 ]
  run_validation SONAR_ORGANIZATION=my-org SONAR_PROJECT_KEY=my-org_my.project:main
  [ "${status}" -eq 0 ]
  run_validation SONAR_HOST_URL=http://sonarqube.internal:9000/sonar SONAR_PROJECT_KEY=my-project
  [ "${status}" -eq 0 ]
}

@test "SonarQube rejects missing or malformed configuration" {
  local assignment message
  while IFS='|' read -r assignment message; do
    run_validation "${assignment}"
    [ "${status}" -eq 1 ]
    [[ "${output}" == "::error::${message}"* ]]
  done << 'CASES'
SONAR_TOKEN=|secrets.SONAR_TOKEN is required
SONAR_HOST_URL=|host-url (sonarqube-host-url)
SONAR_HOST_URL=sonarqube.example.com|host-url (sonarqube-host-url)
SONAR_ORGANIZATION=org -Dsonar.host.url=https://example.com|organization (sonarqube-organization)
SONAR_PROJECT_KEY=key -Dsonar.host.url=https://example.com|project-key (sonarqube-project-key)
CASES
}

@test "SonarQube validates configuration before checkout and pins the official action" {
  [ "$(yq -r '.jobs."sonarqube-scan".steps[0].name' "${WORKFLOW}")" = "Validate SonarQube configuration" ]
  [ "$(yq -r '.jobs."sonarqube-scan".steps[1].with."fetch-depth"' "${WORKFLOW}")" = 0 ]
  [ "$(yq -r '.jobs."sonarqube-scan".steps[1].with."persist-credentials"' "${WORKFLOW}")" = false ]
  [[ "$(yq -r '.jobs."sonarqube-scan".steps[2].uses' "${WORKFLOW}")" =~ ^SonarSource/sonarqube-scan-action@[a-f0-9]{40}$ ]]
}
