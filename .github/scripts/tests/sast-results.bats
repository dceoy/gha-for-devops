#!/usr/bin/env bats

bats_require_minimum_version 1.5.0

setup() {
  REPO_ROOT="$(git -C "${BATS_TEST_DIRNAME}" rev-parse --show-toplevel)"
}

evaluate_script() {
  yq -r ".jobs.\"$1-scan\".steps[] | select(.name == \"Evaluate findings\") | .run" "${REPO_ROOT}/.github/workflows/$1.yml"
}

run_evaluate() {
  export GITHUB_STEP_SUMMARY="${BATS_TEST_TMPDIR}/summary" GITHUB_OUTPUT="${BATS_TEST_TMPDIR}/output"
  : > "${GITHUB_STEP_SUMMARY}"
  : > "${GITHUB_OUTPUT}"
  evaluate_script semgrep > "${BATS_TEST_TMPDIR}/evaluate.sh"
  cd "${REPO_ROOT}/.github" || return
  run env SCANNER=Semgrep FAIL_ON=error "GITHUB_WORKSPACE=${REPO_ROOT}" "RAW_RESULTS=${BATS_TEST_TMPDIR}/raw.json" \
    "RESULTS=${BATS_TEST_TMPDIR}/results.json" "$@" bash -euo pipefail "${BATS_TEST_TMPDIR}/evaluate.sh"
}

write_results() {
  jq -n --arg root "${REPO_ROOT}" '{results: [
    {check_id: "a.sql", path: "x/../src/./a.py", start: {line: 4}, extra: {severity: "WARNING", message: "careful"}},
    {check_id: "b.info", path: ($root + "/top.py"), start: {line: 5}, extra: {severity: "INFO", message: "note"}},
    {check_id: "c.leak", path: "c.py", start: {line: 6}, extra: {severity: "WARNING", message: "token hunter2", metadata: {cwe: ["CWE-798: Use of Hard-coded Credentials"]}}},
    {check_id: "d.ignored", path: "d.py", start: {line: 7}, extra: {severity: "ERROR", message: "ignored", is_ignored: true}}
  ]}' > "${BATS_TEST_TMPDIR}/raw.json"
}

@test "Semgrep and Opengrep evaluate findings identically" {
  diff <(evaluate_script semgrep) <(evaluate_script opengrep)
}

@test "SAST results use repository paths, common severities, and no secret values" {
  write_results
  run_evaluate
  [ "${status}" -eq 0 ]
  jq -e '[.findings[] | [.rule, .severity, .path, .line]] == [
    ["a.sql", "WARNING", ".github/src/a.py", 4], ["b.info", "INFO", "top.py", 5], ["c.leak", "WARNING", ".github/c.py", 6]]' "${BATS_TEST_TMPDIR}/results.json"
  run ! grep -Fq hunter2 "${BATS_TEST_TMPDIR}/results.json"
  grep -Fxq 'Semgrep: 3 findings (ERROR 0, WARNING 2, INFO 1)' "${GITHUB_STEP_SUMMARY}"
  sed -n 's/^results=//p' "${GITHUB_OUTPUT}" | jq -e '.scanner == "Semgrep" and .truncated == false and [.findings[].severity] == ["WARNING", "WARNING", "INFO"] and (.findings | all(.code | length == 16))'
}

@test "SAST fails only on findings at or above fail-on" {
  write_results
  run_evaluate FAIL_ON=warning
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"::error::2 findings reached the fail-on (sast-fail-on) severity 'warning'."* ]]
  run_evaluate FAIL_ON=info
  [[ "${output}" == *'::error::3 findings'* ]]
  local severity
  for severity in ERROR HIGH CRITICAL UNKNOWN; do
    jq -n --arg severity "${severity}" '{results: [{check_id: "a", path: "a", start: {line: 1}, extra: {severity: $severity, message: "m"}}]}' > "${BATS_TEST_TMPDIR}/raw.json"
    run_evaluate
    [ "${status}" -eq 1 ]
    grep -Fq 'results=' "${GITHUB_OUTPUT}"
  done
  run_evaluate FAIL_ON=none
  [ "${status}" -eq 0 ]
  run_evaluate FAIL_ON=critical
  [ "${status}" -eq 1 ]
}

@test "SAST reports zero findings and rejects missing or malformed scanner output" {
  echo '{"results":[]}' > "${BATS_TEST_TMPDIR}/raw.json"
  run_evaluate
  [ "${status}" -eq 0 ]
  grep -Fxq 'Semgrep: 0 findings' "${GITHUB_STEP_SUMMARY}"
  echo '{"errors":[]}' > "${BATS_TEST_TMPDIR}/raw.json"
  run_evaluate
  [ "${status}" -ne 0 ]
  rm "${BATS_TEST_TMPDIR}/raw.json"
  run_evaluate
  [ "${status}" -ne 0 ]
  [ ! -s "${GITHUB_OUTPUT}" ]
}

@test "SAST job outputs stay below the environment limit and keep the most severe findings" {
  jq -n '("x" * 600) as $long | {results: [range(500) | {check_id: "r\(.)", path: "a.py", start: {line: 1}, extra: {severity: (if . == 499 then "ERROR" else "INFO" end), message: $long}}]}' > "${BATS_TEST_TMPDIR}/raw.json"
  run_evaluate
  [ "${status}" -eq 1 ]
  [ "$(wc -c < "${GITHUB_OUTPUT}")" -lt 120000 ]
  sed -n 's/^results=//p' "${GITHUB_OUTPUT}" | jq -e '.truncated and .findings[0].rule == "r499"'
}

@test "SAST findings carry a hash of the flagged line without its whitespace" {
  mkdir -p "${BATS_TEST_TMPDIR}/repo"
  cd "${BATS_TEST_TMPDIR}/repo" || return
  git init -q .
  git -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m one
  printf 'first\n  run( cmd )\nrun(cmd)\nother\n' > "a b.py"
  jq -n '{results: [range(2; 5) | {check_id: "r", path: "a b.py", start: {line: .}, extra: {severity: "INFO", message: "m"}}]}' > "${BATS_TEST_TMPDIR}/raw.json"
  evaluate_script semgrep > "${BATS_TEST_TMPDIR}/evaluate.sh"
  : > "${BATS_TEST_TMPDIR}/output"
  run env SCANNER=Semgrep FAIL_ON=error "GITHUB_WORKSPACE=${PWD}" "RAW_RESULTS=${BATS_TEST_TMPDIR}/raw.json" "RESULTS=${BATS_TEST_TMPDIR}/results.json" \
    "GITHUB_STEP_SUMMARY=${BATS_TEST_TMPDIR}/summary" "GITHUB_OUTPUT=${BATS_TEST_TMPDIR}/output" bash -euo pipefail "${BATS_TEST_TMPDIR}/evaluate.sh"
  [ "${status}" -eq 0 ]
  sed -n 's/^results=//p' "${BATS_TEST_TMPDIR}/output" | jq -e '.findings | .[0].code == .[1].code and .[1].code != .[2].code'
}
