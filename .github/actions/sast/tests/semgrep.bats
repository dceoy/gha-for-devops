#!/usr/bin/env bats

bats_require_minimum_version 1.5.0

setup() {
  export CALL_LOG="${BATS_TEST_TMPDIR}/calls"
  export SARIF_FILE="${BATS_TEST_TMPDIR}/scan.sarif"
  export SCAN_RESULT='{"runs": [{"tool": {"driver": {"name": "Scanner"}}, "results": []}]}'
  mkdir -p "${BATS_TEST_TMPDIR}/bin"
}

# The first argument is the scanner.
run_scan() {
  cat > "${BATS_TEST_TMPDIR}/bin/scanner" << 'SH'
#!/usr/bin/env bash
printf '%s\n' "$@" > "${CALL_LOG}"
printf '%s' "${SCAN_RESULT}" > "${SARIF_FILE}.raw"
exit "${SCANNER_EXIT_CODE:-0}"
SH
  cat > "${BATS_TEST_TMPDIR}/bin/mise" << 'SH'
#!/usr/bin/env bash
[[ "${*:1:4}" == "--no-config x ${TOOL} --" ]] || exit 99
exec "${@:5}"
SH
  chmod +x "${BATS_TEST_TMPDIR}/bin/scanner" "${BATS_TEST_TMPDIR}/bin/mise"
  ln -sf scanner "${BATS_TEST_TMPDIR}/bin/opengrep"
  ln -sf scanner "${BATS_TEST_TMPDIR}/bin/uvx"
  run env "PATH=${BATS_TEST_TMPDIR}/bin:${PATH}" "SCANNER=$1" TOOL=aqua:opengrep/opengrep@1.0.1 CONFIG= INCLUDES= FILE_NAMES= EXCLUDE_RULES= EXCLUDE_COOLDOWN_RULES= \
    "${@:2}" "${BATS_TEST_DIRNAME}/../scripts/semgrep.sh"
}

@test "Semgrep and Opengrep scan the current directory with p/default" {
  run_scan semgrep
  [ "${status}" -eq 0 ]
  [ "$(paste -sd ' ' "${CALL_LOG}")" = "semgrep scan --metrics off --sarif-output ${SARIF_FILE}.raw --config p/default -- ." ]
  run_scan opengrep
  [ "${status}" -eq 0 ]
  [ "$(paste -sd ' ' "${CALL_LOG}")" = "scan --sarif-output ${SARIF_FILE}.raw --config p/default -- ." ]
  jq -e '.runs[0].results == []' "${SARIF_FILE}"
}

@test "Rule sources, includes, and rule exclusions become separate arguments" {
  run_scan opengrep "CONFIG=p/default"$'\n'"rules dir/custom.yml" "INCLUDES=*.py"$'\n\n'"*.go" EXCLUDE_RULES=noisy-rule
  [ "${status}" -eq 0 ]
  tail -n +4 "${CALL_LOG}" | diff - /dev/fd/3 3<< 'ARGS'
--config
p/default
--config
rules dir/custom.yml
--include
*.py
--include
*.go
--exclude-rule
noisy-rule
--
.
ARGS
}

@test "Cooldown rules are excluded only on request" {
  run_scan semgrep EXCLUDE_COOLDOWN_RULES=false
  run ! grep -Fxq -- --exclude-rule "${CALL_LOG}"
  run_scan semgrep EXCLUDE_COOLDOWN_RULES=true
  [ "${status}" -eq 0 ]
  [ "$(grep -A1 -Fx -- --exclude-rule "${CALL_LOG}" | grep -Ec '^package_managers\..+(cooldown|minimum-release-age|min-release-age|minimal-age-gate)$')" -eq 9 ]
}

@test "A failed scan keeps the scanner's exit code" {
  local code
  for code in 1 2 7; do
    run_scan opengrep "SCANNER_EXIT_CODE=${code}"
    [ "${status}" -eq "${code}" ]
    [ ! -e "${SARIF_FILE}" ]
  done
}

@test "A config input without entries is rejected" {
  run_scan opengrep CONFIG=$'\n'
  [ "${status}" -eq 1 ]
  [[ "${output}" == '::error::The config input produced no entries.' ]]
  [ ! -e "${CALL_LOG}" ]
}

@test "file-names selects tracked files by git pathspec" {
  cd "${BATS_TEST_TMPDIR}" || return
  mkdir -p repo/bin repo/vendor
  cd repo || return
  git init --quiet
  touch "bin/a b.sh" vendor/v.sh
  git add .
  run_scan opengrep "FILE_NAMES=*.sh"$'\n'":!:vendor/**"
  [ "${status}" -eq 0 ]
  [ "$(tail -n 2 "${CALL_LOG}")" = "--"$'\n'"bin/a b.sh" ]
  rm "${CALL_LOG}"
  run_scan semgrep "FILE_NAMES=*.py"
  [ "${status}" -eq 0 ]
  [ ! -e "${CALL_LOG}" ]
  jq -e '.runs[0] | .tool.driver.name == "Semgrep OSS" and .results == []' "${SARIF_FILE}"
  rm "${SARIF_FILE}"
  run_scan opengrep FILE_NAMES=$'\n'
  [ "${status}" -eq 1 ]
  run_scan opengrep "FILE_NAMES=:(glob,literal)*.sh"
  [ "${status}" -eq 128 ]
  [ ! -e "${CALL_LOG}" ]
  [ ! -e "${SARIF_FILE}" ]
}

@test "Only the parse notifications that two curl rules always produce are dropped" {
  SCAN_RESULT="$(jq -n '
    def notification($id; $text): {descriptor: {id: $id}, level: "warning", message: {text: $text}};
    "yaml.github-actions.security.curl-eval.curl-eval" as $eval | "yaml.github-actions.security.gha-curl-pipe-shell.gha-curl-pipe-shell" as $pipe
    | {runs: [{results: [], invocations: [{toolExecutionNotifications: [
      ($eval, $pipe | notification("Syntax error"; "Syntax error at line a.yml:2:\n When parsing a snippet as Bash for metavariable-pattern in rule \u0027\(.)\u0027, `import os` was unexpected")),
      ($eval, $pipe | notification("Internal matching error"; "Internal matching error when running \(.) on a.yml:\nrule \(.): metavariable-pattern failed when parsing $SHELL\u0027s content as Bash: import os")),
      notification("Syntax error"; "kept: Syntax error at line a.py:2:\n `x` was unexpected"),
      notification("Syntax error"; "kept: Syntax error at line b.yml:3:\n When parsing a snippet as Bash for metavariable-pattern in rule \u0027some.other.rule\u0027, `<` was unexpected"),
      notification("Timeout"; "kept: Timeout when running \($eval) on c.yml"),
      notification("Internal matching error"; "kept: Internal matching error when running \($eval) on d.yml:\nOutOfMemoryError while matching")
    ]}]}]}')"
  run_scan semgrep
  [ "${status}" -eq 0 ]
  jq -e '[.runs[0].invocations[0].toolExecutionNotifications[].message.text | startswith("kept: ")] == [true, true, true, true]' "${SARIF_FILE}"
}
