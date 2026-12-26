#!/usr/bin/env bats

bats_require_minimum_version 1.5.0

setup() {
  export CALL_LOG="${BATS_TEST_TMPDIR}/calls"
  export REPORT_SOURCE="${BATS_TEST_TMPDIR}/source.json"
  SARIF_FILE="${BATS_TEST_TMPDIR}/scan.sarif"
  mkdir -p "${BATS_TEST_TMPDIR}/bin"
}

run_scan() {
  cat > "${BATS_TEST_TMPDIR}/bin/bearer" << 'SH'
#!/usr/bin/env bash
printf '%s\n' "$@" > "${CALL_LOG}"
cp "${REPORT_SOURCE}" "${DIRECTORY}/bearer.json"
exit "${BEARER_EXIT_CODE:-0}"
SH
  cat > "${BATS_TEST_TMPDIR}/bin/git" << 'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" > "${CALL_LOG}.git"
SH
  cat > "${BATS_TEST_TMPDIR}/bin/mise" << 'SH'
#!/usr/bin/env bash
[[ "${*:1:4}" == "--no-config x ${TOOL} --" ]] || exit 99
exec "${@:5}"
SH
  chmod +x "${BATS_TEST_TMPDIR}"/bin/*
  run env "PATH=${BATS_TEST_TMPDIR}/bin:${PATH}" "DIRECTORY=${BATS_TEST_TMPDIR}" "SARIF_FILE=${SARIF_FILE}" \
    TOOL=aqua:Bearer/bearer@1.0.2 BEARER_RULES_VERSION=v1.2.3 LANGUAGES= "$@" "${BATS_TEST_DIRNAME}/../scripts/bearer.sh"
}

@test "Bearer uses only the pinned rules and does not look up versions online" {
  echo '{"findings": null, "errors": []}' > "${REPORT_SOURCE}"
  run_scan LANGUAGES=go,python
  [ "${status}" -eq 0 ]
  [ "$(cat "${CALL_LOG}.git")" = "clone --quiet --depth 1 --branch v1.2.3 https://github.com/Bearer/bearer-rules.git ${BATS_TEST_TMPDIR}/bearer-rules" ]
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
${BATS_TEST_TMPDIR}/bearer-rules/rules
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
