#!/usr/bin/env bats

bats_require_minimum_version 1.5.0

setup() {
  REPO_ROOT="$(git -C "${BATS_TEST_DIRNAME}" rev-parse --show-toplevel)"
  ACTION="${REPO_ROOT}/.github/actions/report-sast/action.yml"
  SARIF="${BATS_TEST_TMPDIR}/input.sarif"
  REPORT="${BATS_TEST_TMPDIR}/report.sarif"
  export GITHUB_STEP_SUMMARY="${BATS_TEST_TMPDIR}/summary" GITHUB_OUTPUT="${BATS_TEST_TMPDIR}/output"
}

run_prepare() {
  : > "${GITHUB_STEP_SUMMARY}"
  : > "${GITHUB_OUTPUT}"
  yq -r '.runs.steps[] | select(.id == "prepare") | .run' "${ACTION}" > "${BATS_TEST_TMPDIR}/prepare.sh"
  cd "${REPO_ROOT}" || return
  run env FAIL_ON=error BASE_PATH=. CATEGORY=test "GITHUB_WORKSPACE=${REPO_ROOT}" "SARIF_FILE=${SARIF}" "REPORT=${REPORT}" "$@" \
    bash -euo pipefail "${BATS_TEST_TMPDIR}/prepare.sh"
}

write_sarif() {
  jq -n --arg root "${REPO_ROOT}" '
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
  run_prepare BASE_PATH=.github
  [ "${status}" -eq 0 ]
  [ "${output}" = 'Scanner: 4 findings' ]
  jq -e --arg root "${REPO_ROOT}" '[.runs[0].results[] | [.ruleId, .level, .message.text, .locations[0].physicalLocation.artifactLocation.uri]] == [
    ["note", "note", "INFO: careful", ".github/src/a.py"],
    ["rule-level", "error", "ERROR: bad\n```\n::error::injected", ".github/b.py"],
    ["no-level", "warning", "WARNING: unknown", "file://\($root)/top.py"],
    ["hardcoded-token", "warning", "WARNING: Possible hard-coded secret. The value is omitted.", ".github/c.py"]]' "${REPORT}"
  run ! grep -Fq hunter2 "${REPORT}"
  grep -Fxq '### Scanner: 4 findings' "${GITHUB_STEP_SUMMARY}"
  grep -Fxq '.github/b.py:4 rule-level ERROR: bad     ::error::injected' "${GITHUB_STEP_SUMMARY}"
}

@test "A finding keeps its fingerprint when code around it changes" {
  local first
  cd "${BATS_TEST_TMPDIR}" || return
  mkdir -p repo && cd repo || return
  yq -r '.runs.steps[] | select(.id == "prepare") | .run' "${ACTION}" > ../prepare.sh
  fingerprints() {
    jq -n --argjson lines "$1" '{runs: [{tool: {driver: {name: "Scanner"}}, results: [$lines[] | {ruleId: "r", level: "note", message: {text: "m"}, locations: [{physicalLocation: {artifactLocation: {uri: "a%20b.py"}, region: {startLine: .}}}]}]}]}' > "${SARIF}"
    env FAIL_ON=error BASE_PATH=. CATEGORY=test "GITHUB_WORKSPACE=${PWD}" "SARIF_FILE=${SARIF}" "REPORT=${REPORT}" bash -euo pipefail ../prepare.sh > /dev/null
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

@test "SAST blocks only findings at or above fail-on" {
  local expected fail_on blocking
  write_sarif
  for expected in error:1 warning:3 info:4 none:0; do
    IFS=: read -r fail_on blocking <<< "${expected}"
    run_prepare "FAIL_ON=${fail_on}"
    [ "${status}" -eq 0 ]
    grep -Fxq "blocking=${blocking}" "${GITHUB_OUTPUT}"
  done
  run_prepare FAIL_ON=critical
  [ "${status}" -eq 1 ]
  [[ "${output}" == *'::error::fail-on (sast-fail-on) must be'* ]]
  [ "$(yq -r '.runs.steps[] | select(.name == "Enforce the severity threshold") | .if' "${ACTION}")" = "steps.prepare.outputs.blocking != '0'" ]
}

@test "The job summary says when it lists only the most severe findings" {
  jq -n '{runs: [{tool: {driver: {name: "Scanner"}}, results: [range(1002) | {ruleId: "r\(.)", level: (if . == 1001 then "error" else "note" end), message: {text: "m"}, locations: [{physicalLocation: {artifactLocation: {uri: "none.py"}}}]}]}]}' > "${SARIF}"
  run_prepare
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
  run_prepare
  [ "${status}" -eq 0 ]
  [ "${output}" = 'Scanner: 0 findings'$'\n''::warning::Scanner could not scan all code. The job summary lists the reasons.' ]
  [ "$(cat "${GITHUB_STEP_SUMMARY}")" = "$(printf '%s\n' '### Scanner: 0 findings' '```text' 'Not fully scanned:' 'Syntax error: Syntax error at line a.py:2:' 'Timeout: Timeout when running r on b.py' '```')" ]
}

@test "SAST ignores the curl rules' metavariable-pattern Bash parse notifications" {
  jq -n '{runs: [{tool: {driver: {name: "Scanner"}}, results: [], invocations: [{executionSuccessful: true, toolExecutionNotifications: [
    {descriptor: {id: "Syntax error"}, level: "warning", message: {text: "Syntax error at line python.yml:204:\n When parsing a snippet as Bash for metavariable-pattern in rule '\''yaml.github-actions.security.curl-eval.curl-eval'\'', `import os` was unexpected"}},
    {descriptor: {id: "Syntax error"}, level: "warning", message: {text: "Syntax error at line r.yml:77:\n When parsing a snippet as Bash for metavariable-pattern in rule '\''yaml.github-actions.security.gha-curl-pipe-shell.gha-curl-pipe-shell'\'', `(` was unexpected"}},
    {descriptor: {id: "Internal matching error"}, level: "warning", message: {text: "Internal matching error when running yaml.github-actions.security.curl-eval.curl-eval on python.yml:\nrule yaml.github-actions.security.curl-eval.curl-eval: metavariable-pattern failed when parsing $SHELL'\''s content as Bash: import os"}},
    {descriptor: {id: "Internal matching error"}, level: "warning", message: {text: "Internal matching error when running yaml.github-actions.security.gha-curl-pipe-shell.gha-curl-pipe-shell on r.yml:\nrule yaml.github-actions.security.gha-curl-pipe-shell.gha-curl-pipe-shell: metavariable-pattern failed when parsing $SHELL'\''s content as Bash: install.packages(pkgs)"}}]}]}]}' > "${SARIF}"
  run_prepare
  [ "${status}" -eq 0 ]
  [ "${output}" = 'Scanner: 0 findings' ]
  [ "$(cat "${GITHUB_STEP_SUMMARY}")" = '### Scanner: 0 findings' ]
}

@test "SAST still reports other skipped-code notifications mentioning the curl rules" {
  jq -n '{runs: [{tool: {driver: {name: "Scanner"}}, results: [], invocations: [{executionSuccessful: true, toolExecutionNotifications: [
    {descriptor: {id: "Syntax error"}, level: "warning", message: {text: "Syntax error at line a.py:2:\n `hunter2` was unexpected"}},
    {descriptor: {id: "Syntax error"}, level: "warning", message: {text: "Syntax error at line b.yml:3:\n When parsing a snippet as Bash for metavariable-pattern in rule '\''some.other.rule'\'', `<` was unexpected"}},
    {descriptor: {id: "Timeout"}, level: "warning", message: {text: "Timeout when running yaml.github-actions.security.curl-eval.curl-eval on c.yml"}},
    {descriptor: {id: "Internal matching error"}, level: "error", message: {text: "Internal matching error when running yaml.github-actions.security.curl-eval.curl-eval on d.yml:\nOutOfMemoryError while matching"}}]}]}]}' > "${SARIF}"
  run_prepare
  [ "${status}" -eq 0 ]
  [ "${output}" = 'Scanner: 0 findings'$'\n''::warning::Scanner could not scan all code. The job summary lists the reasons.' ]
  [ "$(cat "${GITHUB_STEP_SUMMARY}")" = "$(printf '%s\n' '### Scanner: 0 findings' '```text' 'Not fully scanned:' 'Internal matching error: Internal matching error when running yaml.github-actions.security.curl-eval.curl-eval on d.yml:' 'Syntax error: Syntax error at line a.py:2:' 'Syntax error: Syntax error at line b.yml:3:' 'Timeout: Timeout when running yaml.github-actions.security.curl-eval.curl-eval on c.yml' '```')" ]
}

@test "SAST reports zero findings and rejects missing or malformed scanner output" {
  echo '{"runs":[{"tool":{"driver":{"name":"Scanner"}},"results":[]}]}' > "${SARIF}"
  run_prepare "CATEGORY=CI / . / *.py"$'\n'"*.pyi"$'\n'
  [ "${status}" -eq 0 ]
  [ "$(cat "${GITHUB_STEP_SUMMARY}")" = '### Scanner: 0 findings' ]
  grep -Fxq 'blocking=0' "${GITHUB_OUTPUT}"
  grep -Exq 'category=CI / \. / \*\.py \*\.pyi ?' "${GITHUB_OUTPUT}"
  local malformed
  for malformed in '' '{}' '{"runs":[{"tool":{"driver":{"name":"Scanner"}}}]}'; do
    printf '%s' "${malformed}" > "${SARIF}"
    run_prepare
    [ "${status}" -ne 0 ]
  done
  rm "${SARIF}"
  run_prepare
  [ "${status}" -ne 0 ]
}

@test "A rejected upload does not fail the scan, and every scanner reports through the action" {
  local file step
  step='.runs.steps[] | select(.name == "Upload findings to GitHub code scanning")'
  [ "$(yq -r "${step} | .\"continue-on-error\"" "${ACTION}")" = true ]
  [[ "$(yq -r "${step} | .uses" "${ACTION}")" =~ ^github/codeql-action/upload-sarif@[a-f0-9]{40}$ ]]
  for file in semgrep opengrep sonarqube sast-scan; do
    [ "$(yq -r '[.jobs[].steps // [] | .[] | select((.uses // "") == "$/.github/actions/report-sast")] | length' "${REPO_ROOT}/.github/workflows/${file}.yml")" = 1 ]
  done
}
