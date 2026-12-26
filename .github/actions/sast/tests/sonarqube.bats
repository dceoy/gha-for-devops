#!/usr/bin/env bats

bats_require_minimum_version 1.5.0

setup() {
  SCRIPTS="${BATS_TEST_DIRNAME}/../scripts"
}

run_start() {
  mkdir -p "${BATS_TEST_TMPDIR}/bin"
  cat > "${BATS_TEST_TMPDIR}/bin/docker" << 'SH'
#!/usr/bin/env bash
case "$1" in
  info) exit "${DOCKER_INFO_EXIT_CODE:-0}" ;;
  run)
    printf '%s\n' "$*" > "${CALL_LOG}"
    echo container-id
    ;;
  port) echo 127.0.0.1:49153 ;;
  inspect) echo "${CONTAINER_RUNNING:-true}" ;;
esac
SH
  cat > "${BATS_TEST_TMPDIR}/bin/curl" << 'SH'
#!/usr/bin/env bash
case "${!#}" in
  */api/system/status) echo "{\"status\": \"${SERVER_STATUS:-UP}\"}" ;;
  */api/user_tokens/generate) echo '{"token": "generated"}' ;;
esac
SH
  chmod +x "${BATS_TEST_TMPDIR}/bin/docker" "${BATS_TEST_TMPDIR}/bin/curl"
  export GITHUB_OUTPUT="${BATS_TEST_TMPDIR}/output" CALL_LOG="${BATS_TEST_TMPDIR}/calls"
  rm -f "${CALL_LOG}"
  : > "${GITHUB_OUTPUT}"
  run env "PATH=${BATS_TEST_TMPDIR}/bin:${PATH}" SONARQUBE_IMAGE=sonarqube:test INCLUDES= "$@" "${SCRIPTS}/sonarqube-start.sh"
}

@test "The temporary server listens on loopback only and overrides the caller's server settings" {
  run_start "INCLUDES=Dockerfile*"$'\n\n'"*.dockerfile"
  [ "${status}" -eq 0 ]
  [[ "$(cat "${CALL_LOG}")" == *'--publish 127.0.0.1::9000'*'sonarqube:test' ]]
  grep -Fxq container=container-id "${GITHUB_OUTPUT}"
  grep -Fxq url=http://127.0.0.1:49153 "${GITHUB_OUTPUT}"
  grep -Fxq token=generated "${GITHUB_OUTPUT}"
  [[ "${output}" == *'::add-mask::generated'* ]]
  grep -Fxq 'args=-Dsonar.inclusions=**/Dockerfile*,**/*.dockerfile -Dsonar.qualitygate.wait=false -Dsonar.host.url=http://127.0.0.1:49153 -Dsonar.projectKey=local-scan' "${GITHUB_OUTPUT}"
  run_start
  grep -q '^args=-Dsonar.qualitygate.wait=false' "${GITHUB_OUTPUT}"
}

@test "The temporary server is not started without Docker or with unsupported patterns" {
  run_start DOCKER_INFO_EXIT_CODE=1
  [ "${status}" -eq 1 ]
  [[ "${output}" == '::error::The sonarqube scanner requires a runner with Docker.' ]]
  run_start "INCLUDES=*.py -Dsonar.host.url=https://example.com"
  [ "${status}" -eq 1 ]
  [[ "${output}" == '::error::includes contains'* ]]
  [ ! -e "${CALL_LOG}" ]
}

@test "A server that stops while starting fails the scan but is still known to the cleanup" {
  run_start SERVER_STATUS=STARTING CONTAINER_RUNNING=false
  [ "${status}" -eq 1 ]
  [[ "${output}" == *'did not start.'* ]]
  [ "$(cat "${GITHUB_OUTPUT}")" = container=container-id ]
}

run_collect() {
  mkdir -p "${BATS_TEST_TMPDIR}/bin"
  cat > "${BATS_TEST_TMPDIR}/bin/curl" << 'SH'
#!/usr/bin/env bash
case "${!#}" in
  */api/ce/component*) printf '{"queue":[],"current":{"status":"%s"}}' "${CE_STATUS:-SUCCESS}" ;;
  *impactSoftwareQualities=SECURITY*) cat "${SECURITY_RESPONSE}" ;;
esac
SH
  chmod +x "${BATS_TEST_TMPDIR}/bin/curl"
  run env "PATH=${BATS_TEST_TMPDIR}/bin:${PATH}" "DIRECTORY=${BATS_TEST_TMPDIR}" SONAR_TOKEN=dummy \
    SONAR_HOST_URL=http://127.0.0.1:9000 "SARIF_FILE=${BATS_TEST_TMPDIR}/sonarqube.sarif" \
    "SECURITY_RESPONSE=${BATS_TEST_TMPDIR}/security.json" "$@" "${SCRIPTS}/sonarqube-collect.sh"
}

@test "The temporary server reports its security findings as SARIF" {
  cat > "${BATS_TEST_TMPDIR}/security.json" << 'JSON'
{"paging":{"total":2},"issues":[
  {"component":"local-scan:src/<b>.py","line":3,"rule":"python:S1","message":"bad\n::error::injected ##[error]x","impacts":[{"softwareQuality":"SECURITY","severity":"BLOCKER"}]},
  {"component":"local-scan:a.py","rule":"python:S2","message":"meh","impacts":[{"softwareQuality":"RELIABILITY","severity":"HIGH"},{"softwareQuality":"SECURITY","severity":"MEDIUM"}]}]}
JSON
  run_collect
  [ "${status}" -eq 0 ]
  jq -e '.runs[0] | .tool.driver.name == "SonarQube" and [.results[] | [.ruleId, .level, .message.text, (.locations[0].physicalLocation | .artifactLocation.uri, .region.startLine)]] == [
    ["python:S1", "error", "bad\n::error::injected ##[error]x", "src/<b>.py", 3], ["python:S2", "warning", "meh", "a.py", 1]]' "${BATS_TEST_TMPDIR}/sonarqube.sarif"
}

@test "Scans accept no security findings and fail on a failed analysis" {
  echo '{"paging":{"total":0},"issues":[]}' > "${BATS_TEST_TMPDIR}/security.json"
  run_collect
  [ "${status}" -eq 0 ]
  jq -e '.runs[0].results == []' "${BATS_TEST_TMPDIR}/sonarqube.sarif"
  run_collect CE_STATUS=FAILED
  [ "${status}" -eq 1 ]
  [[ "${output}" == *'could not process the analysis (FAILED)'* ]]
}

@test "Scans fail when SonarQube returns only part of the findings" {
  jq -n '{paging: {total: 10001}, issues: [range(500) | {component: "local-scan:a.py", line: 1, rule: "python:S1", message: "m", impacts: [{softwareQuality: "SECURITY", severity: "LOW"}]}]}' \
    > "${BATS_TEST_TMPDIR}/security.json"
  run_collect
  [ "${status}" -eq 1 ]
  [[ "${output}" == *'returned only part of its findings'* ]]
  [ ! -e "${BATS_TEST_TMPDIR}/sonarqube.sarif" ]
  jq '.paging.total = 10000' "${BATS_TEST_TMPDIR}/security.json" > "${BATS_TEST_TMPDIR}/full.json"
  mv "${BATS_TEST_TMPDIR}/full.json" "${BATS_TEST_TMPDIR}/security.json"
  run_collect
  [ "${status}" -eq 0 ]
  jq -e '.runs[0].results | length == 10000' "${BATS_TEST_TMPDIR}/sonarqube.sarif"
}
