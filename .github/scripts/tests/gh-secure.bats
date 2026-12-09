#!/usr/bin/env bats

bats_require_minimum_version 1.5.0

setup() {
  REPO_ROOT="$(git -C "${BATS_TEST_DIRNAME}" rev-parse --show-toplevel)"
  WORKFLOW="${REPO_ROOT}/.github/workflows/gh-secure.yml"
  VALIDATE_SCRIPT="${BATS_TEST_TMPDIR}/validate.sh"
  RUN_SCRIPT="${BATS_TEST_TMPDIR}/run.sh"
  yq -r '.jobs."gh-secure".steps[] | select(.name == "Validate inputs") | .run' "${WORKFLOW}" > "${VALIDATE_SCRIPT}"
  yq -r '.jobs."gh-secure".steps[] | select(.name == "Run gh secure status") | .run' "${WORKFLOW}" > "${RUN_SCRIPT}"
  export GITHUB_STEP_SUMMARY="${BATS_TEST_TMPDIR}/summary"
  : > "${GITHUB_STEP_SUMMARY}"
  export MOCK_BIN="${BATS_TEST_TMPDIR}/bin"
  mkdir -p "${MOCK_BIN}"
}

run_run() {
  run env \
    PATH="${MOCK_BIN}:${PATH}" \
    GITHUB_STEP_SUMMARY="${GITHUB_STEP_SUMMARY}" \
    LOG_FILE="${BATS_TEST_TMPDIR}/gh-secure.log" \
    TARGET_REPO="${1}" \
    GH_SECURE_SHA='a04d1c144f5d1b63a8aa5cd7946e8ceafa709a2a' \
    HAS_CUSTOM_GH_TOKEN="${2}" \
    bash -euo pipefail "${RUN_SCRIPT}"
}

@test "workflow enforces least-privilege permissions, status-only inputs, and pinned SHA" {
  [ "$(yq -r '.permissions | length' "${WORKFLOW}")" = 0 ]
  [ "$(yq -r '.jobs."gh-secure".permissions.contents' "${WORKFLOW}")" = read ]
  [ "$(yq -r '.on.workflow_call.inputs | keys | join(",")' "${WORKFLOW}")" = "repository,runs-on" ]
  [ "$(yq -r '.on.workflow_call.secrets.GH_TOKEN.required' "${WORKFLOW}")" = false ]
}

@test "workflow supports workflow_dispatch with null repository default and executing-repo fallback" {
  [ "$(yq -r '.on | has("workflow_dispatch")' "${WORKFLOW}")" = true ]
  [ "$(yq -r '.on.workflow_dispatch.inputs | keys | join(",")' "${WORKFLOW}")" = "repository,runs-on" ]
  for trigger in workflow_call workflow_dispatch; do
    [ "$(yq -r ".on.${trigger}.inputs.repository.type" "${WORKFLOW}")" = string ]
    [ "$(yq -r ".on.${trigger}.inputs.repository.default | tag" "${WORKFLOW}")" = '!!null' ]
    [ "$(yq -r ".on.${trigger}.inputs.repository.description | contains(\"executing repository\")" "${WORKFLOW}")" = true ]
    [ "$(yq -r ".on.${trigger}.inputs.runs-on.default" "${WORKFLOW}")" = ubuntu-slim ]
  done
  [ "$(yq -r '.jobs."gh-secure".env.TARGET_REPO' "${WORKFLOW}")" = "\${{ inputs.repository || github.repository }}" ]
  [ "$(yq -r '.jobs."gh-secure".concurrency.group' "${WORKFLOW}")" = "gh-secure-\${{ inputs.repository || github.repository }}" ]
  [ "$(yq -r '.jobs."gh-secure".runs-on' "${WORKFLOW}")" = "\${{ inputs.runs-on || 'ubuntu-slim' }}" ]
  yq -r '.jobs."gh-secure".env.GH_SECURE_SHA' "${WORKFLOW}" | grep -Eq '^[0-9a-f]{40}$'
  [ "$(yq -r '.jobs."gh-secure".steps[] | select(.name == "Install gh-secure extension") | .env.GH_TOKEN' "${WORKFLOW}")" = "\${{ github.token }}" ]
}

@test "validate accepts owner/repo and rejects other repository formats" {
  run env TARGET_REPO='octo-org/other.repo' bash -euo pipefail "${VALIDATE_SCRIPT}"
  [ "${status}" -eq 0 ]

  run env TARGET_REPO='not-a-valid-repo' bash -euo pipefail "${VALIDATE_SCRIPT}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"repository must be in 'owner/repo' format"* ]]

  run env TARGET_REPO='octo-org/repo --extra' bash -euo pipefail "${VALIDATE_SCRIPT}"
  [ "${status}" -ne 0 ]
}

write_feature_mock() {
  # Mock gh: the repository preflight read succeeds. `gh secure status` performs the five feature reads through
  # PATH (i.e. the run-step shim) like the real extension; the read matching MOCK_FAIL_ENDPOINT returns HTTP MOCK_FAIL_CODE.
  cat > "${MOCK_BIN}/gh" << 'EOF2'
#!/usr/bin/env bash
if [[ "${1:-}" == "api" ]]; then
  if [[ "${2:-}" =~ ^repos/[^/]+/[^/]+$ ]]; then
    printf 'main\n'
    exit 0
  fi
  code='200 OK'
  [[ -n "${MOCK_FAIL_ENDPOINT:-}" && "${2:-}" == *"${MOCK_FAIL_ENDPOINT}"* ]] && code="${MOCK_FAIL_CODE}"
  [[ -n "${GH_DEBUG:-}" ]] && printf '< HTTP/2.0 %s\n' "${code}" >&2
  [[ "${code}" == 2* ]] || exit 1
  printf '{}\n'
  exit 0
fi
if [[ "${1:-}" == "secure" ]]; then
  for endpoint in branches/main/protection private-vulnerability-reporting vulnerability-alerts automated-security-fixes code-scanning/default-setup; do
    gh api "repos/${4}/${endpoint}" --jq '.enabled' > /dev/null 2>&1 || true
  done
  printf 'ARGS=%s\n' "$*"
  printf '  ✓ 6/6 features enabled\n'
  exit "${MOCK_SECURE_EXIT:-0}"
fi
EOF2
  chmod +x "${MOCK_BIN}/gh"
}

@test "run step invokes gh secure status and writes the summary" {
  write_feature_mock

  run_run octo-org/demo-repo false
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"ARGS=secure status --repo octo-org/demo-repo"* ]]
  [[ "${output}" == *"::notice::Running gh secure status with GITHUB_TOKEN"* ]]
  grep -Fq "Repository: \`octo-org/demo-repo\`" "${GITHUB_STEP_SUMMARY}"
  grep -Fq "Pinned ref: \`a04d1c144f5d1b63a8aa5cd7946e8ceafa709a2a\`" "${GITHUB_STEP_SUMMARY}"

  run_run octo-org/demo-repo true
  [ "${status}" -eq 0 ]
  [[ "${output}" != *"::notice::"* ]]
}

@test "run step propagates gh secure failure" {
  write_feature_mock

  MOCK_SECURE_EXIT=3 run_run octo-org/demo-repo true
  [ "${status}" -eq 3 ]
}

@test "run step fails without invoking gh secure when the repository is inaccessible" {
  cat > "${MOCK_BIN}/gh" << 'EOF2'
#!/usr/bin/env bash
set -euo pipefail
printf 'ARGS=%s\n' "$*"
if [[ "${1:-}" == "api" ]]; then
  exit 1
fi
EOF2
  chmod +x "${MOCK_BIN}/gh"

  run_run octo-org/missing-repo true
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"Cannot access repository 'octo-org/missing-repo'"* ]]
  [[ "${output}" != *"ARGS=secure status"* ]]
}

@test "run step fails without a summary when the extension's own feature read errors after a successful preflight" {
  write_feature_mock
  for endpoint in branches/main/protection private-vulnerability-reporting vulnerability-alerts automated-security-fixes code-scanning/default-setup; do
    : > "${GITHUB_STEP_SUMMARY}"
    MOCK_FAIL_ENDPOINT="${endpoint}" MOCK_FAIL_CODE='503 Service Unavailable' run_run octo-org/demo-repo true
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"::error::Feature read '"*"HTTP 503"* ]]
    [ ! -s "${GITHUB_STEP_SUMMARY}" ]
  done
}

@test "run step treats a 404 as confirmed disabled only for endpoints where 404 means disabled" {
  write_feature_mock
  for endpoint in branches/main/protection vulnerability-alerts automated-security-fixes; do
    : > "${GITHUB_STEP_SUMMARY}"
    MOCK_FAIL_ENDPOINT="${endpoint}" MOCK_FAIL_CODE='404 Not Found' run_run octo-org/demo-repo true
    [ "${status}" -eq 0 ]
    [[ "${output}" == *"ARGS=secure status --repo octo-org/demo-repo"* ]]
    grep -Fq "Repository: \`octo-org/demo-repo\`" "${GITHUB_STEP_SUMMARY}"
  done
}

@test "run step fails on a 404 from CodeQL default setup or private vulnerability reporting" {
  write_feature_mock
  for pair in code-scanning/default-setup:code-scanning-default-setup private-vulnerability-reporting:private-vulnerability-reporting; do
    : > "${GITHUB_STEP_SUMMARY}"
    MOCK_FAIL_ENDPOINT="${pair%%:*}" MOCK_FAIL_CODE='404 Not Found' run_run octo-org/demo-repo true
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"Feature read '${pair#*:}'"*"HTTP 404"* ]]
    [ ! -s "${GITHUB_STEP_SUMMARY}" ]
  done
}

@test "run step fails when a feature read is forbidden or returns no status" {
  write_feature_mock
  MOCK_FAIL_ENDPOINT=vulnerability-alerts MOCK_FAIL_CODE='403 Forbidden' run_run octo-org/demo-repo true
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"HTTP 403"* ]]

  MOCK_FAIL_ENDPOINT=vulnerability-alerts MOCK_FAIL_CODE='' run_run octo-org/demo-repo true
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"HTTP none"* ]]
}

@test "run step fails when gh secure status does not perform the guarded feature reads" {
  cat > "${MOCK_BIN}/gh" << 'EOF2'
#!/usr/bin/env bash
[[ "${1:-}" == "api" ]] && printf 'main\n'
exit 0
EOF2
  chmod +x "${MOCK_BIN}/gh"

  run_run octo-org/demo-repo true
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"did not read"* ]]
}
