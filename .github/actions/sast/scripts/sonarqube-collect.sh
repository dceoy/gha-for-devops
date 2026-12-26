#!/usr/bin/env bash
#
# Collect the security findings from the temporary SonarQube server as SARIF.

set -euo pipefail

api() {
  printf 'header = "Authorization: Bearer %s"' "${SONAR_TOKEN}" \
    | curl --silent --show-error --fail --noproxy '*' --config - "${SONAR_HOST_URL}/api/$1"
}

deadline=$((SECONDS + 300))
until status="$(api "ce/component?component=local-scan" | jq -r 'if .queue == [] then .current.status // "" else "" end')" && [[ -n "${status}" ]]; do
  if ((SECONDS >= deadline)); then
    echo "::error::The temporary SonarQube server did not finish processing the analysis."
    exit 1
  fi
  sleep 2
done
if [[ "${status}" != SUCCESS ]]; then
  echo "::error::The temporary SonarQube server could not process the analysis (${status})."
  exit 1
fi

# The API returns at most 10,000 findings per query.
for page in {1..20}; do
  response="${DIRECTORY}/sonarqube-issues-${page}.json"
  api "issues/search?components=local-scan&resolved=false&impactSoftwareQualities=SECURITY&ps=500&p=${page}" > "${response}"
  if ((page * 500 >= $(jq .paging.total "${response}"))); then
    break
  fi
done
if ! jq -es '([.[].issues[]] | length) >= .[0].paging.total' "${DIRECTORY}"/sonarqube-issues-*.json > /dev/null; then
  echo "::error::SonarQube returned only part of its findings. Narrow the scan with path or includes."
  exit 1
fi

jq -s '[.[].issues[]] as $issues | {version: "2.1.0", runs: [{
  tool: {driver: {name: "SonarQube", rules: ([$issues[].rule] | unique | map({id: ., name: ., shortDescription: {text: .}}))}},
  results: ($issues | map({
    ruleId: .rule,
    level: (.impacts[] | select(.softwareQuality == "SECURITY") | {MEDIUM: "warning", LOW: "note", INFO: "note"}[.severity] // "error"),
    message: {text: .message},
    locations: [{physicalLocation: {artifactLocation: {uri: (.component | sub("^[^:]*:"; ""))}, region: {startLine: (.line // 1)}}}]
  }))
}]}' "${DIRECTORY}"/sonarqube-issues-*.json > "${SARIF_FILE}"
