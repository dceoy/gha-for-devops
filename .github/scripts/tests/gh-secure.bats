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
  # Mock gh: the repository preflight read succeeds. `gh secure status` performs its reads through PATH (i.e. the
  # run-step shim) like the real extension: the default-branch and push-protection repository metadata reads plus the
  # five feature reads. The read whose command line contains MOCK_FAIL_ENDPOINT returns HTTP MOCK_FAIL_CODE; with a
  # 2xx code, MOCK_FAIL_RC makes gh exit non-zero anyway (e.g. malformed JSON for --jq). MOCK_DEFAULT_BRANCH is the real
  # default branch and MOCK_SECURE_BRANCH forces the branch the extension checks. MOCK_TOKEN_PERMS is the
  # "<default_workflow_permissions> <can_approve_pull_request_reviews>" output of the workflow permissions read.
  cat > "${MOCK_BIN}/gh" << 'EOF2'
#!/usr/bin/env bash
if [[ "${1:-}" == "api" ]]; then
  if [[ -z "${GH_DEBUG:-}" && "${2:-}" =~ ^repos/[^/]+/[^/]+$ ]]; then
    printf '%s\n' "${MOCK_DEFAULT_BRANCH:-main}"
    exit 0
  fi
  code='200 OK'
  [[ -n "${MOCK_FAIL_ENDPOINT:-}" && "$*" == *"${MOCK_FAIL_ENDPOINT}"* ]] && code="${MOCK_FAIL_CODE}"
  [[ -n "${GH_DEBUG:-}" ]] && printf '< HTTP/2.0 %s\n' "${code}" >&2
  [[ "${code}" == 2* ]] || exit 1
  [[ -n "${MOCK_FAIL_ENDPOINT:-}" && "$*" == *"${MOCK_FAIL_ENDPOINT}"* && -n "${MOCK_FAIL_RC:-}" ]] && exit "${MOCK_FAIL_RC}"
  [[ "$*" == *default_branch* ]] && printf '%s\n' "${MOCK_DEFAULT_BRANCH:-main}" && exit 0
  [[ "${2:-}" == */actions/permissions/workflow ]] && printf '%s\n' "${MOCK_TOKEN_PERMS-read false}" && exit 0
  printf '{}\n'
  exit 0
fi
if [[ "${1:-}" == "secure" ]]; then
  branch="$(gh api "repos/${4}" --jq '.default_branch' 2> /dev/null || echo main)"
  branch="${MOCK_SECURE_BRANCH:-${branch}}"
  gh api "repos/${4}/branches/${branch}/protection" --jq '.enabled' > /dev/null 2>&1 || true
  gh api "repos/${4}" --jq '.security_and_analysis.secret_scanning_push_protection.status' > /dev/null 2>&1 || true
  for endpoint in private-vulnerability-reporting vulnerability-alerts automated-security-fixes code-scanning/default-setup; do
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

  run_run octo-org/demo-repo true
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"ARGS=secure status --repo octo-org/demo-repo"* ]]
  grep -Fq "Repository: \`octo-org/demo-repo\`" "${GITHUB_STEP_SUMMARY}"
  grep -Fq "Pinned ref: \`a04d1c144f5d1b63a8aa5cd7946e8ceafa709a2a\`" "${GITHUB_STEP_SUMMARY}"

  run_run octo-org/demo-repo true
  [ "${status}" -eq 0 ]
  [[ "${output}" != *"::notice::"* ]]
}

@test "run step fails with a clear message when secrets.GH_TOKEN is not provided" {
  run_run octo-org/demo-repo false
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"secrets.GH_TOKEN is required"* ]]
  [ ! -s "${GITHUB_STEP_SUMMARY}" ]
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
  for endpoint in default_branch secret_scanning_push_protection branches/main/protection private-vulnerability-reporting vulnerability-alerts automated-security-fixes code-scanning/default-setup; do
    : > "${GITHUB_STEP_SUMMARY}"
    MOCK_FAIL_ENDPOINT="${endpoint}" MOCK_FAIL_CODE='503 Service Unavailable' run_run octo-org/demo-repo true
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"::error::Feature read '"*"HTTP 503"* ]]
    [ ! -s "${GITHUB_STEP_SUMMARY}" ]
  done
}

@test "run step fails when a read exits non-zero despite HTTP 200" {
  write_feature_mock
  for endpoint in default_branch secret_scanning_push_protection branches/main/protection private-vulnerability-reporting vulnerability-alerts automated-security-fixes code-scanning/default-setup; do
    : > "${GITHUB_STEP_SUMMARY}"
    MOCK_FAIL_ENDPOINT="${endpoint}" MOCK_FAIL_CODE='200 OK' MOCK_FAIL_RC=1 run_run octo-org/demo-repo true
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"::error::Feature read '"*"HTTP 200 with gh exit code 1"* ]]
    [ ! -s "${GITHUB_STEP_SUMMARY}" ]
  done
}

@test "run step fails when the repository metadata reads return 404" {
  write_feature_mock
  MOCK_FAIL_ENDPOINT=secret_scanning_push_protection MOCK_FAIL_CODE='404 Not Found' run_run octo-org/demo-repo true
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"Feature read 'repo-push-protection'"*"HTTP 404"* ]]
}

@test "run step requires branch protection to be read for the real default branch" {
  write_feature_mock

  MOCK_DEFAULT_BRANCH=trunk run_run octo-org/demo-repo true
  [ "${status}" -eq 0 ]

  : > "${GITHUB_STEP_SUMMARY}"
  MOCK_DEFAULT_BRANCH=trunk MOCK_SECURE_BRANCH=main run_run octo-org/demo-repo true
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"checked branch protection at 'repos/octo-org/demo-repo/branches/main/protection' instead of 'repos/octo-org/demo-repo/branches/trunk/protection'"* ]]
  [ ! -s "${GITHUB_STEP_SUMMARY}" ]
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

@test "run step reports compliant GITHUB_TOKEN default workflow permissions in the summary" {
  write_feature_mock

  run_run octo-org/demo-repo true
  [ "${status}" -eq 0 ]
  grep -Fq "default_workflow_permissions: \`read\`" "${GITHUB_STEP_SUMMARY}"
  grep -Fq "can_approve_pull_request_reviews: \`false\`" "${GITHUB_STEP_SUMMARY}"
  grep -Fq "Status: compliant" "${GITHUB_STEP_SUMMARY}"
}

@test "run step fails on non-compliant GITHUB_TOKEN default workflow permissions" {
  write_feature_mock
  for perms in 'write false' 'read true' 'write true'; do
    : > "${GITHUB_STEP_SUMMARY}"
    MOCK_TOKEN_PERMS="${perms}" run_run octo-org/demo-repo true
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"::error::GITHUB_TOKEN default workflow permissions"*"default_workflow_permissions=${perms% *}, can_approve_pull_request_reviews=${perms#* }"* ]]
    grep -Fq "default_workflow_permissions: \`${perms% *}\`" "${GITHUB_STEP_SUMMARY}"
    grep -Fq "can_approve_pull_request_reviews: \`${perms#* }\`" "${GITHUB_STEP_SUMMARY}"
    grep -Fq "Status: NON-COMPLIANT" "${GITHUB_STEP_SUMMARY}"
  done
}

@test "run step fails when the default workflow permissions read errors or is unreadable" {
  write_feature_mock
  MOCK_FAIL_ENDPOINT=actions/permissions/workflow MOCK_FAIL_CODE='403 Forbidden' run_run octo-org/demo-repo true
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"::error::Cannot read the default workflow permissions of 'octo-org/demo-repo'"* ]]
  [ ! -s "${GITHUB_STEP_SUMMARY}" ]

  for perms in '' 'null null' 'read'; do
    MOCK_TOKEN_PERMS="${perms}" run_run octo-org/demo-repo true
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"::error::Cannot read the default workflow permissions"* ]]
    [ ! -s "${GITHUB_STEP_SUMMARY}" ]
  done
}

@test "run step never mutates the default workflow permissions" {
  write_feature_mock
  run_run octo-org/demo-repo true
  [ "${status}" -eq 0 ]
  run ! grep -Eq -- '(-X|--method)|--input' "${RUN_SCRIPT}"
}
