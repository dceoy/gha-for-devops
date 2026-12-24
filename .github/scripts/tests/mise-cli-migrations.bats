#!/usr/bin/env bats

bats_require_minimum_version 1.5.0

setup() {
  REPO_ROOT="$(git -C "${BATS_TEST_DIRNAME}" rev-parse --show-toplevel)"
  DOCKER_LINT="${REPO_ROOT}/.github/workflows/docker-lint-and-scan.yml"
  TERRAFORM_LINT="${REPO_ROOT}/.github/workflows/terraform-lint-and-scan.yml"
  CFN_LINT="${REPO_ROOT}/.github/workflows/aws-cloudformation-lint.yml"
  CHECKOV_SCAN="${REPO_ROOT}/.github/workflows/checkov.yml"
  SCORECARD="${REPO_ROOT}/.github/workflows/scorecard.yml"

  export RUNNER_TEMP="${BATS_TEST_TMPDIR}/runner"
  mkdir -p "${RUNNER_TEMP}" "${BATS_TEST_TMPDIR}/bin"
  export PATH="${BATS_TEST_TMPDIR}/bin:${PATH}"

  for cmd in hadolint checkov scorecard; do
    cat > "${BATS_TEST_TMPDIR}/bin/${cmd}" << 'SH'
#!/usr/bin/env bash
printf '%s\n' "$@" > "${STUB_ARGS}"
printf '%s\n' "${BC_API_KEY-__UNSET__}" > "${STUB_ENV}"
exit "${STUB_EXIT_CODE:-0}"
SH
    chmod +x "${BATS_TEST_TMPDIR}/bin/${cmd}"
  done

  cat > "${BATS_TEST_TMPDIR}/bin/uvx" << 'SH'
#!/usr/bin/env bash
if [[ "${1:-}" == '--from' ]]; then
  shift 2
fi
exec "$@"
SH
  chmod +x "${BATS_TEST_TMPDIR}/bin/uvx"

  export STUB_ARGS="${BATS_TEST_TMPDIR}/stub-args"
  export STUB_ENV="${BATS_TEST_TMPDIR}/stub-env"
}

@test "Hadolint runs via pinned mise on ubuntu-slim and supports recursive and single-file modes" {
  [ "$(yq -r '.on.workflow_call.inputs."runs-on".default' "${DOCKER_LINT}")" = ubuntu-slim ]
  [ "$(yq -r '.jobs."docker-lint-and-scan".env.MISE_USE_VERSIONS_HOST_TRACK' "${DOCKER_LINT}")" = false ]
  yq -r '.jobs."docker-lint-and-scan".env.HADOLINT_VERSION' "${DOCKER_LINT}" | grep -Eq '^v[0-9]+\.[0-9]+\.[0-9]+$'
  yq -r '.jobs."docker-lint-and-scan".steps[] | select(.name == "Set up Hadolint with mise") | .uses' "${DOCKER_LINT}" \
    | grep -Eq '^jdx/mise-action@[a-f0-9]{40}$'
  run ! grep -Fq 'hadolint/hadolint-action' "${DOCKER_LINT}"

  yq -r '.jobs."docker-lint-and-scan".steps[] | select(.name == "Lint the code using hadolint") | .run' "${DOCKER_LINT}" > "${BATS_TEST_TMPDIR}/hadolint.sh"
  local work="${BATS_TEST_TMPDIR}/work"
  mkdir -p "${work}/app" "${work}/.git" "${work}/.devcontainer" "${work}/.hidden/app" \
    "${work}/services/app" "${work}/services/.hidden" "${work}/services/.hidden/app" "${work}/services/.devcontainer"
  touch "${work}/Dockerfile" "${work}/app/Dockerfile" "${work}/.git/Dockerfile" \
    "${work}/.devcontainer/Dockerfile" "${work}/.hidden/app/Dockerfile" \
    "${work}/services/app/Dockerfile" "${work}/services/.hidden/Dockerfile" \
    "${work}/services/.hidden/app/Dockerfile" "${work}/services/.devcontainer/Dockerfile"

  cd "${work}"
  run env HADOLINT_DOCKERFILE=Dockerfile HADOLINT_FAILURE_THRESHOLD=warning HADOLINT_RECURSIVE=true bash -euo pipefail "${BATS_TEST_TMPDIR}/hadolint.sh"
  [ "${status}" -eq 0 ]
  mapfile -t args < "${STUB_ARGS}"
  [[ " ${args[*]} " == *" --failure-threshold warning -- ./Dockerfile ./app/Dockerfile ./services/app/Dockerfile "* ]]
  [[ " ${args[*]} " != *".git/Dockerfile"* ]]
  [[ " ${args[*]} " != *".devcontainer/Dockerfile"* ]]
  [[ " ${args[*]} " != *".hidden/app/Dockerfile"* ]]
  [[ " ${args[*]} " != *"services/.hidden/Dockerfile"* ]]
  [[ " ${args[*]} " != *"services/.hidden/app/Dockerfile"* ]]
  [[ " ${args[*]} " != *"services/.devcontainer/Dockerfile"* ]]

  run env HADOLINT_DOCKERFILE=.devcontainer/Dockerfile HADOLINT_FAILURE_THRESHOLD=error HADOLINT_RECURSIVE=true bash -euo pipefail "${BATS_TEST_TMPDIR}/hadolint.sh"
  [ "${status}" -eq 0 ]
  mapfile -t args < "${STUB_ARGS}"
  [[ " ${args[*]} " == *" --failure-threshold error -- ./.devcontainer/Dockerfile ./services/.devcontainer/Dockerfile "* ]]

  run env HADOLINT_DOCKERFILE=services/.devcontainer/Dockerfile HADOLINT_FAILURE_THRESHOLD=error HADOLINT_RECURSIVE=true bash -euo pipefail "${BATS_TEST_TMPDIR}/hadolint.sh"
  [ "${status}" -eq 0 ]
  mapfile -t args < "${STUB_ARGS}"
  [[ " ${args[*]} " == *" --failure-threshold error -- ./services/.devcontainer/Dockerfile "* ]]

  run env HADOLINT_DOCKERFILE=.hidden/app/Dockerfile HADOLINT_FAILURE_THRESHOLD=error HADOLINT_RECURSIVE=true bash -euo pipefail "${BATS_TEST_TMPDIR}/hadolint.sh"
  [ "${status}" -eq 0 ]
  mapfile -t args < "${STUB_ARGS}"
  [[ " ${args[*]} " == *" --failure-threshold error -- ./.hidden/app/Dockerfile ./services/.hidden/app/Dockerfile "* ]]

  run env HADOLINT_DOCKERFILE=./.devcontainer/Dockerfile HADOLINT_FAILURE_THRESHOLD=error HADOLINT_RECURSIVE=true bash -euo pipefail "${BATS_TEST_TMPDIR}/hadolint.sh"
  [ "${status}" -eq 0 ]
  mapfile -t args < "${STUB_ARGS}"
  [[ " ${args[*]} " == *" --failure-threshold error -- ./.devcontainer/Dockerfile ./services/.devcontainer/Dockerfile "* ]]

  run env HADOLINT_DOCKERFILE=MissingDockerfile HADOLINT_FAILURE_THRESHOLD=error HADOLINT_RECURSIVE=true bash -euo pipefail "${BATS_TEST_TMPDIR}/hadolint.sh"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"No files matching 'MissingDockerfile' found."* ]]

  run env HADOLINT_DOCKERFILE=app/Dockerfile HADOLINT_FAILURE_THRESHOLD=error HADOLINT_RECURSIVE=false bash -euo pipefail "${BATS_TEST_TMPDIR}/hadolint.sh"
  [ "${status}" -eq 0 ]
  mapfile -t args < "${STUB_ARGS}"
  [[ " ${args[*]} " == *" --failure-threshold error -- app/Dockerfile "* ]]

  run env HADOLINT_DOCKERFILE=app/Dockerfile HADOLINT_FAILURE_THRESHOLD=error HADOLINT_RECURSIVE=true bash -euo pipefail "${BATS_TEST_TMPDIR}/hadolint.sh"
  [ "${status}" -eq 0 ]
  mapfile -t args < "${STUB_ARGS}"
  [[ " ${args[*]} " == *" --failure-threshold error -- ./app/Dockerfile ./services/app/Dockerfile "* ]]
}

@test "Checkov runs via reusable checkov.yml on ubuntu-slim and maps all CLI flags" {
  [ "$(yq -r '.on.workflow_call.inputs."runs-on".default' "${CHECKOV_SCAN}")" = ubuntu-slim ]
  yq -r '.jobs."checkov-scan".env.CHECKOV_VERSION' "${CHECKOV_SCAN}" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$'
  yq -r '.jobs."checkov-scan".steps[] | select(.name == "Setup uv") | .uses' "${CHECKOV_SCAN}" \
    | grep -Eq '^astral-sh/setup-uv@[a-f0-9]{40}$'
  run ! grep -Fq 'jdx/mise-action' "${CHECKOV_SCAN}"
  [ "$(yq -r '.jobs."checkov-scan".uses' "${TERRAFORM_LINT}")" = '$/.github/workflows/checkov.yml' ]
  [ "$(yq -r '.jobs."checkov-scan".uses' "${CFN_LINT}")" = '$/.github/workflows/checkov.yml' ]
  [ "$(yq -r '.on.workflow_call.inputs."runs-on".default' "${CFN_LINT}")" = ubuntu-slim ]
  for wf in "${CHECKOV_SCAN}" "${TERRAFORM_LINT}" "${CFN_LINT}"; do
    run ! grep -Fq 'bridgecrewio/checkov-action' "${wf}"
  done

  yq -r '.jobs."checkov-scan".steps[] | select(.name == "Run Checkov") | .run' "${CHECKOV_SCAN}" > "${BATS_TEST_TMPDIR}/checkov.sh"
  local checkov_version
  checkov_version="$(yq -r '.jobs."checkov-scan".env.CHECKOV_VERSION' "${CHECKOV_SCAN}")"

  run env \
    CHECKOV_VERSION="${checkov_version}" \
    CHECKOV_DIRECTORY=infra \
    CHECKOV_FRAMEWORK=terraform,dockerfile \
    CHECKOV_SKIP_FRAMEWORK=secrets \
    CHECKOV_CHECK=CKV_AWS_1 \
    CHECKOV_SKIP_CHECK=CKV_DOCKER_2 \
    CHECKOV_CONFIG_FILE=.checkov.yml \
    CHECKOV_OUTPUT_FORMAT='cli, sarif' \
    CHECKOV_OUTPUT_FILE_PATH=console,results.sarif \
    CHECKOV_SOFT_FAIL=true \
    BC_API_KEY='' \
    bash -euo pipefail "${BATS_TEST_TMPDIR}/checkov.sh"
  [ "${status}" -eq 0 ]
  mapfile -t args < "${STUB_ARGS}"
  [[ " ${args[*]} " == *" --directory infra "* ]]
  [[ " ${args[*]} " == *" --framework terraform,dockerfile "* ]]
  [[ " ${args[*]} " == *" --skip-framework secrets "* ]]
  [[ " ${args[*]} " == *" --check CKV_AWS_1 "* ]]
  [[ " ${args[*]} " == *" --skip-check CKV_DOCKER_2 "* ]]
  [[ " ${args[*]} " == *" --config-file .checkov.yml "* ]]
  [[ " ${args[*]} " == *" -o cli -o sarif "* ]]
  [[ " ${args[*]} " == *" --output-file-path console,results.sarif "* ]]
  [[ " ${args[*]} " == *" --soft-fail "* ]]
  [ "$(cat "${STUB_ENV}")" = '__UNSET__' ]

  run env \
    CHECKOV_VERSION="${checkov_version}" \
    CHECKOV_DIRECTORY=. \
    CHECKOV_FRAMEWORK='' \
    CHECKOV_SKIP_FRAMEWORK='' \
    CHECKOV_CHECK='' \
    CHECKOV_SKIP_CHECK='' \
    CHECKOV_CONFIG_FILE='' \
    CHECKOV_OUTPUT_FORMAT='' \
    CHECKOV_OUTPUT_FILE_PATH='' \
    CHECKOV_SOFT_FAIL=false \
    BC_API_KEY='dummy-secret-key' \
    GITHUB_REPOSITORY=owner/repo \
    GITHUB_REF_NAME=main \
    GITHUB_HEAD_REF='' \
    bash -euo pipefail "${BATS_TEST_TMPDIR}/checkov.sh"
  [ "${status}" -eq 0 ]
  mapfile -t args < "${STUB_ARGS}"
  [[ " ${args[*]} " == *" --repo-id owner/repo "* ]]
  [[ " ${args[*]} " == *" --branch main "* ]]
  [[ " ${args[*]} " != *"dummy-secret-key"* ]]
  [ "$(cat "${STUB_ENV}")" = 'dummy-secret-key' ]

  run env \
    CHECKOV_VERSION="${checkov_version}" \
    CHECKOV_DIRECTORY=. \
    CHECKOV_FRAMEWORK='' \
    CHECKOV_SKIP_FRAMEWORK='' \
    CHECKOV_CHECK='' \
    CHECKOV_SKIP_CHECK='' \
    CHECKOV_CONFIG_FILE='' \
    CHECKOV_OUTPUT_FORMAT='' \
    CHECKOV_OUTPUT_FILE_PATH='' \
    CHECKOV_SOFT_FAIL=false \
    BC_API_KEY='dummy-secret-key' \
    GITHUB_REPOSITORY=owner/repo \
    GITHUB_REF_NAME='42/merge' \
    GITHUB_HEAD_REF='feature-branch' \
    bash -euo pipefail "${BATS_TEST_TMPDIR}/checkov.sh"
  [ "${status}" -eq 0 ]
  mapfile -t args < "${STUB_ARGS}"
  [[ " ${args[*]} " == *" --repo-id owner/repo "* ]]
  [[ " ${args[*]} " == *" --branch feature-branch "* ]]
  [[ " ${args[*]} " != *"dummy-secret-key"* ]]
  [ "$(cat "${STUB_ENV}")" = 'dummy-secret-key' ]
}

@test "Scorecard CLI runs against GITHUB_REPOSITORY and writes JSON output" {
  yq -r '.jobs."scorecard-assessment".steps[] | select(.name == "Run OpenSSF Scorecard") | .run' "${SCORECARD}" > "${BATS_TEST_TMPDIR}/scorecard.sh"
  run env \
    GITHUB_SERVER_URL=https://github.com \
    GITHUB_REPOSITORY=dceoy/example \
    GITHUB_AUTH_TOKEN=tok \
    RESULT_FILE="${RUNNER_TEMP}/scorecard.json" \
    bash -euo pipefail "${BATS_TEST_TMPDIR}/scorecard.sh"
  [ "${status}" -eq 0 ]
  mapfile -t args < "${STUB_ARGS}"
  [[ " ${args[*]} " == *" --repo=https://github.com/dceoy/example "* ]]
  [[ " ${args[*]} " == *" --format=json "* ]]
  [[ " ${args[*]} " == *" --output=${RUNNER_TEMP}/scorecard.json "* ]]
}
