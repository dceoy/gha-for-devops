#!/usr/bin/env bats

bats_require_minimum_version 1.5.0

setup() {
  export GITHUB_ACTION_PATH="${BATS_TEST_DIRNAME}/.." GITHUB_OUTPUT="${BATS_TEST_TMPDIR}/output" RUNNER_TEMP="${BATS_TEST_TMPDIR}"
  export WORKFLOW=CI VISIBILITY=public PULL_REQUEST=1 OPENGREP_VERSION=1.0.1 BEARER_VERSION=1.0.2 REVIEWDOG_VERSION=1.0.3
}

# The first argument holds the inputs that differ from the defaults, as jq object members.
prepare() {
  : > "${GITHUB_OUTPUT}"
  INPUTS="$(jq -n "{path: \".\", config: \"\", includes: \"\", \"file-names\": \"\", \"exclude-rules\": \"\", \"exclude-cooldown-rules\": \"\",
    languages: \"\", args: \"\", \"fail-on\": \"error\", \"report-to\": \"auto\"} + {$1}")"
  export INPUTS
  run "${GITHUB_ACTION_PATH}/scripts/prepare.sh"
}

output_of() {
  sed -n "s/^$1=//p" "${GITHUB_OUTPUT}"
}

@test "Every scanner accepts its own inputs and rejects the others" {
  local scanner input
  local -A supported=(
    [semgrep]=" config includes file-names exclude-rules exclude-cooldown-rules "
    [opengrep]=" config includes file-names exclude-rules exclude-cooldown-rules "
    [bearer]=" languages "
    [sonarqube]=" includes args "
    [trivy]=" config languages "
  )
  for scanner in "${!supported[@]}"; do
    prepare "scanner: \"${scanner}\""
    [ "${status}" -eq 0 ]
    for input in config includes file-names exclude-rules exclude-cooldown-rules languages args; do
      prepare "scanner: \"${scanner}\", \"${input}\": \"true\""
      if [[ "${supported[${scanner}]}" == *" ${input} "* ]]; then
        [ "${status}" -eq 0 ]
      else
        [ "${status}" -eq 1 ]
        [ "${output}" = "::error::The ${scanner} scanner does not support these inputs: ${input}." ]
        [ ! -s "${GITHUB_OUTPUT}" ]
      fi
    done
  done
}

@test "Invalid input values stop the scan before it starts" {
  local inputs message
  while IFS='|' read -r inputs message; do
    prepare "${inputs}"
    [ "${status}" -eq 1 ]
    [[ "${output}" == "::error::${message}"* ]]
    [ ! -s "${GITHUB_OUTPUT}" ]
  done << 'CASES'
scanner: ""|scanner must be
scanner: "codeql"|scanner must be
scanner: "semgrep", "fail-on": "critical"|fail-on must be
scanner: "semgrep", "report-to": "slack"|report-to must be
scanner: "semgrep", "exclude-cooldown-rules": "yes"|exclude-cooldown-rules must be
scanner: "semgrep", "scan-id": "-api"|scan-id must
scanner: "semgrep", "scan-id": "my api"|scan-id must
scanner: "semgrep", "scan-id": "api/"|scan-id must
scanner: "semgrep", "scan-id": "api\nreport-to=x"|scan-id must
scanner: "semgrep", "scan-id": ("a" * 101)|scan-id must
CASES
}

@test "fail-on selects the SARIF levels that block" {
  local expected
  for expected in 'error:["error"]' 'warning:["error","warning"]' 'info:["error","warning","note"]' 'none:[]'; do
    prepare "scanner: \"trivy\", \"fail-on\": \"${expected%%:*}\""
    [ "$(output_of blocking-levels)" = "${expected#*:}" ]
  done
}

@test "Findings go to code scanning in public repositories and to the pull request elsewhere" {
  local visibility pull_request report_to expected
  while IFS='|' read -r visibility pull_request report_to expected; do
    export VISIBILITY="${visibility}" PULL_REQUEST="${pull_request}"
    prepare "scanner: \"semgrep\", \"report-to\": \"${report_to}\""
    [ "${status}" -eq 0 ]
    [ "$(output_of report-to)" = "${expected}" ]
  done << 'CASES'
public|1|auto|code-scanning
public||auto|code-scanning
private|1|auto|pr-review
internal|1|auto|pr-review
|1|auto|pr-review
private||auto|
private|1|code-scanning|code-scanning
public|1|pr-review|pr-review
public||pr-review|
CASES
}

@test "mise installs only the tools that the scan needs" {
  local scanner report_to scanner_tool report_tool
  while IFS='|' read -r scanner report_to scanner_tool report_tool; do
    prepare "scanner: \"${scanner}\", \"report-to\": \"${report_to}\""
    [ "${status}" -eq 0 ]
    [ "$(output_of scanner-tool)" = "${scanner_tool}" ]
    [ "$(output_of report-tool)" = "${report_tool}" ]
  done << 'CASES'
semgrep|code-scanning||
semgrep|pr-review||aqua:reviewdog/reviewdog@1.0.3
opengrep|code-scanning|aqua:opengrep/opengrep@1.0.1|
bearer|pr-review|aqua:Bearer/bearer@1.0.2|aqua:reviewdog/reviewdog@1.0.3
trivy|code-scanning||
CASES
}

@test "The category tells scans of different files apart and stays on one line" {
  prepare 'scanner: "semgrep", path: "src", includes: "*.py\n*.pyi\n", config: "p/python"'
  [ "$(output_of category)" = 'CI / src / p/python *.py *.pyi ' ]
  prepare 'scanner: "bearer"'
  [ "$(output_of category)" = 'CI / . / ' ]
}

@test "The category tells SonarQube scans with different arguments apart without showing the arguments" {
  local api
  prepare 'scanner: "sonarqube", args: "-Dsonar.sources=api"'
  api="$(output_of category)"
  [[ "${api}" =~ ^'CI / . / '[a-f0-9]{12}$ ]]
  prepare 'scanner: "sonarqube", args: "-Dsonar.sources=web"'
  [ "$(output_of category)" != "${api}" ]
  prepare 'scanner: "sonarqube", args: "-Dsonar.sources=api"'
  [ "$(output_of category)" = "${api}" ]
}

@test "scan-id keeps the category when the workflow name or the inputs change" {
  prepare 'scanner: "semgrep", config: "p/python", "scan-id": "api_1.2-x"'
  [ "$(output_of category)" = api_1.2-x ]
  export WORKFLOW=Renamed
  prepare 'scanner: "semgrep", path: "src", includes: "*.py", "scan-id": "api_1.2-x"'
  [ "$(output_of category)" = api_1.2-x ]
  for scanner in opengrep bearer trivy sonarqube; do
    prepare "scanner: \"${scanner}\", \"scan-id\": (\"a\" * 100)"
    [ "${status}" -eq 0 ]
    [ "$(output_of category)" = "$(printf 'a%.0s' {1..100})" ]
  done
}

@test "Each scan gets its own directory" {
  local first
  prepare 'scanner: "semgrep"'
  first="$(output_of directory)"
  [ -d "${first}" ]
  prepare 'scanner: "semgrep"'
  [ "$(output_of directory)" != "${first}" ]
}
