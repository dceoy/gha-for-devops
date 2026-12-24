#!/usr/bin/env bats

bats_require_minimum_version 1.5.0

setup() {
  REPO_ROOT="$(git -C "${BATS_TEST_DIRNAME}" rev-parse --show-toplevel)"
  WORKFLOW="${REPO_ROOT}/.github/workflows/bearer.yml"
  BEARER_VERSION="$(yq -r '.jobs."bearer-scan".env.BEARER_VERSION' "${WORKFLOW}")"
  export CALL_LOG="${BATS_TEST_TMPDIR}/calls"
  export REPORT_SOURCE="${BATS_TEST_TMPDIR}/source.json"
  SARIF_FILE="${BATS_TEST_TMPDIR}/bearer.sarif"
  mkdir -p "${BATS_TEST_TMPDIR}/bin"
}

extract_step() {
  STEP_NAME="$1" yq -r '.jobs."bearer-scan".steps[] | select(.name == strenv(STEP_NAME)) | .run' "${WORKFLOW}" > "${BATS_TEST_TMPDIR}/step.sh"
}

run_scan() {
  cat > "${BATS_TEST_TMPDIR}/bin/bearer" << 'SH'
#!/usr/bin/env bash
printf '%s\n' "$@" > "${CALL_LOG}"
cp "${REPORT_SOURCE}" "${REPORT}"
exit "${BEARER_EXIT_CODE:-0}"
SH
  chmod +x "${BATS_TEST_TMPDIR}/bin/bearer"
  extract_step "Run Bearer SAST scan"
  run env "PATH=${BATS_TEST_TMPDIR}/bin:${PATH}" RUNNER_TEMP=/runner-temp "REPORT=${BATS_TEST_TMPDIR}/bearer.json" \
    "SARIF_FILE=${SARIF_FILE}" BEARER_LANGUAGES= "$@" bash -euo pipefail "${BATS_TEST_TMPDIR}/step.sh"
}

@test "Bearer is installed by mise outside the checkout" {
  local step='.jobs."bearer-scan".steps[] | select(.name == "Set up Bearer with mise")'
  [[ "$(yq -r "${step} | .uses" "${WORKFLOW}")" =~ ^jdx/mise-action@[a-f0-9]{40}$ ]]
  [ "$(yq -r "${step} | .env.MISE_CEILING_PATHS" "${WORKFLOW}")" = "\${{ runner.temp }}" ]
  [ "$(yq -r "${step} | .env.MISE_TRUSTED_CONFIG_PATHS" "${WORKFLOW}")" = "\${{ runner.temp }}" ]
  [ "$(yq -r "${step} | .with.working_directory" "${WORKFLOW}")" = "\${{ runner.temp }}/bearer-mise" ]

  extract_step "Write pinned Bearer mise config"
  run env "RUNNER_TEMP=${BATS_TEST_TMPDIR}/runner-temp" "BEARER_VERSION=${BEARER_VERSION}" \
    bash -euo pipefail "${BATS_TEST_TMPDIR}/step.sh"
  [ "${status}" -eq 0 ]
  printf '[tools]\n"aqua:Bearer/bearer" = "%s"\n' "${BEARER_VERSION}" \
    | diff - "${BATS_TEST_TMPDIR}/runner-temp/bearer-mise/mise.toml"
  rm "${BATS_TEST_TMPDIR}/runner-temp/bearer-mise/mise.toml"
  run env "RUNNER_TEMP=${BATS_TEST_TMPDIR}/runner-temp" "BEARER_VERSION=2.1.3;id" \
    bash -euo pipefail "${BATS_TEST_TMPDIR}/step.sh"
  [ "${status}" -eq 1 ]
  [ ! -e "${BATS_TEST_TMPDIR}/runner-temp/bearer-mise/mise.toml" ]
}

@test "Renovate tracks the pinned Bearer CLI and rules versions" {
  node --input-type=module - "${REPO_ROOT}" << 'JS'
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
const root = process.argv[2];
const cfg = JSON.parse(readFileSync(`${root}/.github/renovate.json`, 'utf8'));
const workflow = readFileSync(`${root}/.github/workflows/bearer.yml`, 'utf8');
const manager = cfg.customManagers.find(m => m.description === 'Update tool versions declared in GitHub Actions workflow env blocks');
const matches = [...workflow.matchAll(new RegExp(manager.matchStrings[0], 'g'))].map(m => m.groups);
assert.deepEqual(matches.map(m => m.depName), ['Bearer/bearer', 'Bearer/bearer-rules']);
assert.match(matches[0].currentValue, /^\d+(?:\.\d+){2}$/);
assert.match(matches[1].currentValue, /^v\d+(?:\.\d+){2}$/);
JS
}

@test "Bearer uses only the pinned rules and does not look up versions online" {
  echo '{"findings": null, "errors": []}' > "${REPORT_SOURCE}"
  run_scan BEARER_LANGUAGES=go,python
  [ "${status}" -eq 0 ]
  diff "${CALL_LOG}" - << ARGS
scan
--scanner
sast
--report
security
--diff=false
--log-level
info
--quiet
--disable-version-check
--disable-default-rules
--external-rule-dir
/runner-temp/bearer-rules/rules
--language
go,python
--severity
critical,high,medium,low,warning
--exit-code
0
--format
jsonv2
--output
${BATS_TEST_TMPDIR}/bearer.json
.
ARGS
  jq -e '.runs[0].results == []' "${SARIF_FILE}"
}

@test "Bearer severities become SARIF levels and locations" {
  jq -n '{errors: [], findings: (["critical", "high", "medium", "low", "warning"] | to_entries | map({
    id: "rule_\(.key % 2)", title: "Title", description: "Help", severity: .value, filename: "app/[id] page.tsx",
    sink: {start: 3, end: 4, column: {start: 5, end: 6}}
  }))}' > "${REPORT_SOURCE}"
  run_scan
  [ "${status}" -eq 0 ]
  jq -e '.runs[0]
    | ([.results[].level] == ["error", "error", "warning", "note", "note"])
      and ([.tool.driver.rules[].id] == ["rule_0", "rule_1"])
      and (.results[0].locations[0].physicalLocation == {
        artifactLocation: {uri: "app/%5Bid%5D%20page.tsx"},
        region: {startLine: 3, startColumn: 5, endLine: 4, endColumn: 6}
      })' "${SARIF_FILE}"
}

@test "A failed Bearer scan does not pass as clean" {
  echo '{"findings": null, "errors": []}' > "${REPORT_SOURCE}"
  run_scan BEARER_EXIT_CODE=1
  [ "${status}" -eq 1 ]
  [ ! -s "${SARIF_FILE}" ]
  jq -n '{findings: null, errors: [{type: "file_error", filename: "big.js", error: "timeout\nreached"}]}' > "${REPORT_SOURCE}"
  run_scan
  [ "${status}" -eq 1 ]
  [[ "${output}" == "::error::Bearer could not scan big.js: timeout reached."* ]]
  [ ! -s "${SARIF_FILE}" ]
  echo "The security report is not yet available for your application." > "${REPORT_SOURCE}"
  run_scan
  [ "${status}" -ne 0 ]
}
