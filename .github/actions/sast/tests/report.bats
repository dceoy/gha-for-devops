#!/usr/bin/env bats

bats_require_minimum_version 1.5.0

setup() {
  SCRIPT="${BATS_TEST_DIRNAME}/../scripts/report.sh"
  WORKSPACE="${BATS_TEST_TMPDIR}/workspace"
  mkdir -p "${WORKSPACE}/lib"
  SARIF="${BATS_TEST_TMPDIR}/input.sarif"
  REPORT="${BATS_TEST_TMPDIR}/report.sarif"
  export GITHUB_STEP_SUMMARY="${BATS_TEST_TMPDIR}/summary" GITHUB_OUTPUT="${BATS_TEST_TMPDIR}/output"
}

run_report() {
  : > "${GITHUB_STEP_SUMMARY}"
  : > "${GITHUB_OUTPUT}"
  cd "${WORKSPACE}" || return
  run env 'BLOCKING_LEVELS=["error"]' BASE_PATH=. "GITHUB_WORKSPACE=${WORKSPACE}" "SARIF_FILE=${SARIF}" "REPORT=${REPORT}" "$@" "${SCRIPT}"
}

write_sarif() {
  jq -n --arg root "${WORKSPACE}" '
    def at($uri): [{physicalLocation: {artifactLocation: {uri: $uri, uriBaseId: "ROOT"}, region: {startLine: 4, snippet: {text: "hunter2"}}}}];
    {version: "2.1.0", runs: [{
      tool: {driver: {name: "Scanner", rules: [{id: "rule-level", defaultConfiguration: {level: "error"}}, {id: "no-level"}]}},
      results: [
        {ruleId: "note", level: "note", message: {text: "careful"}, locations: at("./x/../src/a.py")},
        {ruleId: "rule-level", message: {text: "bad\n```\n::error::injected"}, locations: at("b.py")},
        {ruleId: "no-level", message: {text: "unknown"}, locations: at("file://\($root)/top.py")},
        {ruleId: "hardcoded-token", level: "warning", message: {text: "found hunter2"}, locations: at("c.py")},
        {ruleId: "ignored", level: "error", message: {text: "ignored"}, locations: at("d.py"), suppressions: [{kind: "inSource"}]}
      ]}]}' > "${SARIF}"
}

@test "SAST findings keep the scanner, rule, severity, and repository path without secret values" {
  write_sarif
  run_report BASE_PATH=lib
  [ "${status}" -eq 0 ]
  [ "${output}" = 'Scanner: 4 findings' ]
  jq -e --arg root "${WORKSPACE}" '[.runs[0].results[] | [.ruleId, .level, .message.text, .locations[0].physicalLocation.artifactLocation.uri]] == [
    ["note", "note", "INFO: careful", "lib/src/a.py"],
    ["rule-level", "error", "ERROR: bad\n```\n::error::injected", "lib/b.py"],
    ["no-level", "warning", "WARNING: unknown", "file://\($root)/top.py"],
    ["hardcoded-token", "warning", "WARNING: Possible hard-coded secret. The value is omitted.", "lib/c.py"]]' "${REPORT}"
  run ! grep -Fq hunter2 "${REPORT}"
  grep -Fxq '### Scanner: 4 findings' "${GITHUB_STEP_SUMMARY}"
  grep -Fxq 'lib/b.py:4 rule-level ERROR: bad     ::error::injected' "${GITHUB_STEP_SUMMARY}"
}

@test "A finding keeps its fingerprint when code around it changes" {
  local first
  cd "${WORKSPACE}" || return
  fingerprints() {
    jq -n --argjson lines "$1" '{runs: [{tool: {driver: {name: "Scanner"}}, results: [$lines[] | {ruleId: "r", level: "note", message: {text: "m"}, locations: [{physicalLocation: {artifactLocation: {uri: "a%20b.py"}, region: {startLine: .}}}]}]}]}' > "${SARIF}"
    env 'BLOCKING_LEVELS=[]' BASE_PATH=. "GITHUB_WORKSPACE=${PWD}" "SARIF_FILE=${SARIF}" "REPORT=${REPORT}" "${SCRIPT}" > /dev/null
    jq -r '.runs[0].results[].partialFingerprints.primaryLocationLineHash' "${REPORT}"
  }
  printf 'run(cmd)\nrun(cmd)\nother\n' > "a b.py"
  mapfile -t first < <(fingerprints '[1, 2, 3]')
  [[ "${first[0]}" =~ ^[a-f0-9]{16}:1$ ]]
  [ "${first[1]}" = "${first[0]%:1}:2" ]
  [ "${first[2]%:*}" != "${first[0]%:*}" ]
  printf 'new\n\n  run( cmd )\nchanged\nrun(cmd)\n' > "a b.py"
  [ "$(fingerprints '[3, 5]')" = "${first[0]}"$'\n'"${first[1]}" ]
}

@test "Only findings of the blocking levels count as blocking" {
  local expected
  write_sarif
  for expected in '["error"]:1' '["error","warning"]:3' '["error","warning","note"]:4' '[]:0'; do
    run_report "BLOCKING_LEVELS=${expected%:*}"
    [ "${status}" -eq 0 ]
    grep -Fxq "blocking=${expected##*:}" "${GITHUB_OUTPUT}"
  done
}

@test "The job summary says when it lists only the most severe findings" {
  jq -n '{runs: [{tool: {driver: {name: "Scanner"}}, results: [range(1002) | {ruleId: "r\(.)", level: (if . == 1001 then "error" else "note" end), message: {text: "m"}, locations: [{physicalLocation: {artifactLocation: {uri: "none.py"}}}]}]}]}' > "${SARIF}"
  run_report
  [ "${status}" -eq 0 ]
  [ "$(sed -n 1p "${GITHUB_STEP_SUMMARY}")" = '### Scanner: 1002 findings (first 1000)' ]
  [ "$(sed -n 3p "${GITHUB_STEP_SUMMARY}")" = 'none.py:1 r1001 ERROR: m' ]
  [ "$(wc -l < "${GITHUB_STEP_SUMMARY}")" -eq 1003 ]
  grep -Fxq 'blocking=1' "${GITHUB_OUTPUT}"
}

@test "SAST warns when a scanner skipped code, without quoting it" {
  jq -n '{runs: [{tool: {driver: {name: "Scanner"}}, results: [], invocations: [{executionSuccessful: true, toolExecutionNotifications: [
    {descriptor: {id: "Syntax error"}, level: "warning", message: {text: "Syntax error at line a.py:2:\n `hunter2` was unexpected"}},
    {descriptor: {id: "Timeout"}, level: "warning", message: {text: "Timeout when running r on b.py"}},
    {descriptor: {id: "Info"}, level: "note", message: {text: "nothing"}}]}]}]}' > "${SARIF}"
  run_report
  [ "${status}" -eq 0 ]
  [ "${output}" = 'Scanner: 0 findings'$'\n''::warning::Scanner could not scan all code. The job summary lists the reasons.' ]
  [ "$(cat "${GITHUB_STEP_SUMMARY}")" = "$(printf '%s\n' '### Scanner: 0 findings' '```text' 'Not fully scanned:' 'Syntax error: Syntax error at line a.py:2:' 'Timeout: Timeout when running r on b.py' '```')" ]
}

@test "SAST reports zero findings and rejects missing or malformed scanner output" {
  echo '{"runs":[{"tool":{"driver":{"name":"Scanner"}},"results":[]}]}' > "${SARIF}"
  run_report
  [ "${status}" -eq 0 ]
  [ "$(cat "${GITHUB_STEP_SUMMARY}")" = '### Scanner: 0 findings' ]
  grep -Fxq 'blocking=0' "${GITHUB_OUTPUT}"
  local malformed
  for malformed in '' '{}' '{"runs":[{"tool":{"driver":{"name":"Scanner"}}}]}'; do
    printf '%s' "${malformed}" > "${SARIF}"
    run_report
    [ "${status}" -ne 0 ]
  done
  rm "${SARIF}"
  run_report
  [ "${status}" -ne 0 ]
}
