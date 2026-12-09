#!/usr/bin/env bats

bats_require_minimum_version 1.5.0

setup() {
  REPO_ROOT="$(git -C "${BATS_TEST_DIRNAME}" rev-parse --show-toplevel)"
  WORKFLOW="${REPO_ROOT}/.github/workflows/gh-secure.yml"
  VALIDATE_SCRIPT="${BATS_TEST_TMPDIR}/validate.sh"
  RUN_SCRIPT="${BATS_TEST_TMPDIR}/run.sh"
  yq -r '.jobs."gh-secure".steps[] | select(.id == "validate") | .run' "${WORKFLOW}" > "${VALIDATE_SCRIPT}"
  yq -r '.jobs."gh-secure".steps[] | select(.name == "Run gh secure") | .run' "${WORKFLOW}" > "${RUN_SCRIPT}"
  export GITHUB_OUTPUT="${BATS_TEST_TMPDIR}/output"
  export GITHUB_STEP_SUMMARY="${BATS_TEST_TMPDIR}/summary"
  : > "${GITHUB_OUTPUT}"
  : > "${GITHUB_STEP_SUMMARY}"
  export MOCK_BIN="${BATS_TEST_TMPDIR}/bin"
  mkdir -p "${MOCK_BIN}"
}

run_validate() {
  : > "${GITHUB_OUTPUT}"
  run env \
    GITHUB_OUTPUT="${GITHUB_OUTPUT}" \
    INPUT_MODE="${TEST_MODE:-dry-run}" \
    INPUT_REPOSITORY="${TEST_REPO:-}" \
    INPUT_FEATURES="${TEST_FEATURES:-}" \
    INPUT_GH_SECURE_REF="${TEST_REF:-a04d1c144f5d1b63a8aa5cd7946e8ceafa709a2a}" \
    HAS_CUSTOM_GH_TOKEN="${TEST_HAS_TOKEN:-true}" \
    EVENT_NAME="${TEST_EVENT:-workflow_dispatch}" \
    DEFAULT_REPOSITORY="${TEST_DEFAULT_REPO:-octo-org/demo-repo}" \
    bash -euo pipefail "${VALIDATE_SCRIPT}"
}

@test "workflow enforces least-privilege permissions, dry-run default, and pinned ref" {
  [ "$(yq -r '.permissions | length' "${WORKFLOW}")" = 0 ]
  [ "$(yq -r '.jobs."gh-secure".permissions.contents' "${WORKFLOW}")" = read ]
  [ "$(yq -r '.on.workflow_call.inputs.mode.default' "${WORKFLOW}")" = dry-run ]
  [ "$(yq -r '.on.workflow_call.inputs."allow-legacy-branch-protection-with-rulesets".default' "${WORKFLOW}")" = false ]
  [ "$(yq -r '.on.workflow_call.inputs."fail-on-skipped-or-failed".default' "${WORKFLOW}")" = false ]
  yq -r '.on.workflow_call.inputs."gh-secure-ref".default' "${WORKFLOW}" \
    | grep -Eq '^[0-9a-f]{40}$'
  [ "$(yq -r '.on.workflow_call.secrets.GH_TOKEN.required' "${WORKFLOW}")" = false ]
  [ "$(yq -r '.jobs."gh-secure".steps[] | select(.name == "Install gh-secure extension") | .env.GH_TOKEN' "${WORKFLOW}")" = "\${{ github.token }}" ]
}

@test "validate accepts default dry-run, apply, and status inputs" {
  TEST_MODE=dry-run run_validate
  [ "${status}" -eq 0 ]
  grep -Fxq 'mode=dry-run' "${GITHUB_OUTPUT}"
  grep -Fxq 'target-repo=octo-org/demo-repo' "${GITHUB_OUTPUT}"
  grep -Fxq 'features=' "${GITHUB_OUTPUT}"

  TEST_MODE=apply TEST_REPO='octo-org/other.repo' TEST_FEATURES='bp, dependabot code-scanning' run_validate
  [ "${status}" -eq 0 ]
  grep -Fxq 'mode=apply' "${GITHUB_OUTPUT}"
  grep -Fxq 'target-repo=octo-org/other.repo' "${GITHUB_OUTPUT}"
  grep -Fxq 'features=bp dependabot code-scanning' "${GITHUB_OUTPUT}"

  TEST_MODE=apply TEST_REPO='octo-org/other.repo' TEST_FEATURES=$'bp\ndependabot, code-scanning' run_validate
  [ "${status}" -eq 0 ]
  grep -Fxq 'mode=apply' "${GITHUB_OUTPUT}"
  grep -Fxq 'target-repo=octo-org/other.repo' "${GITHUB_OUTPUT}"
  grep -Fxq 'features=bp dependabot code-scanning' "${GITHUB_OUTPUT}"

  TEST_MODE=status TEST_HAS_TOKEN=false run_validate
  [ "${status}" -eq 0 ]
  grep -Fxq 'mode=status' "${GITHUB_OUTPUT}"
}

@test "validate rejects unsupported mode, pull_request apply, and missing GH_TOKEN" {
  TEST_MODE=invalid run_validate
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"Unsupported mode 'invalid'"* ]]

  TEST_MODE=apply TEST_EVENT=pull_request run_validate
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"mode=apply is not allowed on pull_request events"* ]]

  TEST_MODE=apply TEST_EVENT=pull_request_target run_validate
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"mode=apply is not allowed on pull_request_target events"* ]]

  TEST_MODE=dry-run TEST_HAS_TOKEN=false run_validate
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"secrets.GH_TOKEN is required for mode=dry-run"* ]]

  TEST_MODE=apply TEST_HAS_TOKEN=false run_validate
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"secrets.GH_TOKEN is required for mode=apply"* ]]
}

@test "validate rejects invalid repository, unpinned ref, and invalid features" {
  TEST_REPO='not-a-valid-repo' run_validate
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"repository must be in 'owner/repo' format"* ]]

  TEST_REF='main' run_validate
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"gh-secure-ref must be a full 40-character"* ]]

  TEST_FEATURES='--repo evil/repo' run_validate
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"Unsupported feature '--repo'"* ]]

  TEST_MODE=status TEST_FEATURES='dependabot' run_validate
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"features input cannot be combined with mode=status"* ]]

  TEST_MODE=apply TEST_FEATURES=',' run_validate
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"features input is nonempty but names no supported feature"* ]]

  TEST_MODE=dry-run TEST_FEATURES=' , , ' run_validate
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"features input is nonempty but names no supported feature"* ]]
}

@test "run step invokes gh secure with expected flags, stdin answer, and summary" {
  cat > "${MOCK_BIN}/gh" << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
stdin_val=""
if read -r line; then
  stdin_val="${line}"
fi
printf 'ARGS=%s\n' "$*"
printf 'STDIN=%s\n' "${stdin_val}"
printf '  ✓ 5/5 features would be enabled\n'
EOF
  chmod +x "${MOCK_BIN}/gh"

  run env \
    PATH="${MOCK_BIN}:${PATH}" \
    GITHUB_STEP_SUMMARY="${GITHUB_STEP_SUMMARY}" \
    LOG_FILE="${BATS_TEST_TMPDIR}/dry-run.log" \
    MODE=dry-run \
    TARGET_REPO='octo-org/demo-repo' \
    FEATURES='bp dep' \
    GH_SECURE_REF='a04d1c144f5d1b63a8aa5cd7946e8ceafa709a2a' \
    ALLOW_LEGACY_BP=false \
    FAIL_ON_SKIPPED_OR_FAILED=false \
    HAS_CUSTOM_GH_TOKEN=true \
    bash -euo pipefail "${RUN_SCRIPT}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"ARGS=secure --repo octo-org/demo-repo --yes --dry-run bp dep"* ]]
  [[ "${output}" == *"STDIN=n"* ]]
  grep -Fq "Repository: \`octo-org/demo-repo\`" "${GITHUB_STEP_SUMMARY}"
  grep -Fq "Mode: \`dry-run\`" "${GITHUB_STEP_SUMMARY}"

  : > "${GITHUB_STEP_SUMMARY}"
  run env \
    PATH="${MOCK_BIN}:${PATH}" \
    GITHUB_STEP_SUMMARY="${GITHUB_STEP_SUMMARY}" \
    LOG_FILE="${BATS_TEST_TMPDIR}/apply.log" \
    MODE=apply \
    TARGET_REPO='octo-org/demo-repo' \
    FEATURES='' \
    GH_SECURE_REF='a04d1c144f5d1b63a8aa5cd7946e8ceafa709a2a' \
    ALLOW_LEGACY_BP=true \
    FAIL_ON_SKIPPED_OR_FAILED=false \
    HAS_CUSTOM_GH_TOKEN=true \
    bash -euo pipefail "${RUN_SCRIPT}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"ARGS=secure --repo octo-org/demo-repo --yes"* ]]
  [[ "${output}" != *"--dry-run"* ]]
  [[ "${output}" == *"STDIN=y"* ]]

  : > "${GITHUB_STEP_SUMMARY}"
  run env \
    PATH="${MOCK_BIN}:${PATH}" \
    GITHUB_STEP_SUMMARY="${GITHUB_STEP_SUMMARY}" \
    LOG_FILE="${BATS_TEST_TMPDIR}/status.log" \
    MODE=status \
    TARGET_REPO='octo-org/demo-repo' \
    FEATURES='' \
    GH_SECURE_REF='a04d1c144f5d1b63a8aa5cd7946e8ceafa709a2a' \
    ALLOW_LEGACY_BP=false \
    FAIL_ON_SKIPPED_OR_FAILED=false \
    HAS_CUSTOM_GH_TOKEN=false \
    bash -euo pipefail "${RUN_SCRIPT}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"ARGS=secure status --repo octo-org/demo-repo"* ]]
  [[ "${output}" == *"::notice::Running gh secure status with GITHUB_TOKEN"* ]]
}

@test "run step fails status mode without invoking gh secure when the repository is inaccessible" {
  cat > "${MOCK_BIN}/gh" << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf 'ARGS=%s\n' "$*"
if [[ "${1:-}" == "api" ]]; then
  exit 1
fi
printf '  ✓ 6/6 features enabled\n'
EOF
  chmod +x "${MOCK_BIN}/gh"

  run env \
    PATH="${MOCK_BIN}:${PATH}" \
    GITHUB_STEP_SUMMARY="${GITHUB_STEP_SUMMARY}" \
    LOG_FILE="${BATS_TEST_TMPDIR}/status-inaccessible.log" \
    MODE=status \
    TARGET_REPO='octo-org/missing-repo' \
    FEATURES='' \
    GH_SECURE_REF='a04d1c144f5d1b63a8aa5cd7946e8ceafa709a2a' \
    ALLOW_LEGACY_BP=false \
    FAIL_ON_SKIPPED_OR_FAILED=false \
    HAS_CUSTOM_GH_TOKEN=true \
    bash -euo pipefail "${RUN_SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"Cannot access repository 'octo-org/missing-repo'"* ]]
  [[ "${output}" != *"ARGS=secure status"* ]]
}

@test "run step fails when fail-on-skipped-or-failed is true and features are skipped" {
  cat > "${MOCK_BIN}/gh" << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
cat << 'OUT'
  Skipped / failed:
    ⊘ Code Scanning (CodeQL)
OUT
EOF
  chmod +x "${MOCK_BIN}/gh"

  run env \
    PATH="${MOCK_BIN}:${PATH}" \
    GITHUB_STEP_SUMMARY="${GITHUB_STEP_SUMMARY}" \
    LOG_FILE="${BATS_TEST_TMPDIR}/skipped.log" \
    MODE=apply \
    TARGET_REPO='octo-org/demo-repo' \
    FEATURES='' \
    GH_SECURE_REF='a04d1c144f5d1b63a8aa5cd7946e8ceafa709a2a' \
    ALLOW_LEGACY_BP=false \
    FAIL_ON_SKIPPED_OR_FAILED=true \
    HAS_CUSTOM_GH_TOKEN=true \
    bash -euo pipefail "${RUN_SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"gh secure reported skipped or failed security features"* ]]
}
