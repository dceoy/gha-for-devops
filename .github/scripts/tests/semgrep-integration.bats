#!/usr/bin/env bats

bats_require_minimum_version 1.5.0

setup() {
  REPO_ROOT="$(git -C "${BATS_TEST_DIRNAME}" rev-parse --show-toplevel)"
  SCAN_WORKFLOW="${REPO_ROOT}/.github/workflows/sast-scan.yml"
  SEMGREP_WORKFLOW="${REPO_ROOT}/.github/workflows/semgrep.yml"
  WORKFLOWS=(
    python-package-lint-and-scan.yml
    typescript-package-lint-and-scan.yml
    go-package-lint-and-scan.yml
    shell-lint.yml
    github-actions-lint-and-scan.yml
    terraform-lint-and-scan.yml
    docker-lint-and-scan.yml
    html-lint-and-scan.yml
  )
}

prepare_consumer() {
  mkdir -p "${BATS_TEST_TMPDIR}/bin" "${BATS_TEST_TMPDIR}/consumer/nested"
  CONSUMER="${BATS_TEST_TMPDIR}/consumer"
  export SEMGREP_ARGS="${BATS_TEST_TMPDIR}/semgrep-args"
  export PATH="${BATS_TEST_TMPDIR}/bin:${PATH}"
  cat > "${BATS_TEST_TMPDIR}/bin/uvx" << 'SH'
#!/usr/bin/env bash
printf '%s\0' "$@" > "${SEMGREP_ARGS}"
exit "${SEMGREP_EXIT_CODE:-0}"
SH
  chmod +x "${BATS_TEST_TMPDIR}/bin/uvx"
  git -C "${CONSUMER}" init --quiet
  touch "${CONSUMER}/nested/selected file.sh" "${CONSUMER}/nested/unrelated.sh"
  git -C "${CONSUMER}" add .
}

run_semgrep_step() {
  local directory="$1"
  shift
  local script="${BATS_TEST_TMPDIR}/semgrep-step.sh"
  yq -r '.jobs."semgrep-scan".steps[] | select(.name == "Run Semgrep SAST scan") | .run' "${SEMGREP_WORKFLOW}" > "${script}"
  export SARIF_FILE="${BATS_TEST_TMPDIR}/semgrep.sarif"
  # shellcheck disable=SC2016
  run env "SEMGREP_INCLUDES=*.sh" "SEMGREP_TARGET=." "SEMGREP_FILE_NAMES=" \
    "SEMGREP_EXCLUDE_COOLDOWN_RULES=false" "$@" \
    bash -c 'cd "$1" && exec bash -euo pipefail "$2"' _ "${directory}" "${script}"
}

@test "All eight linters delegate Semgrep to the shared SAST workflow" {
  for workflow in "${WORKFLOWS[@]}"; do
    local path="${REPO_ROOT}/.github/workflows/${workflow}"
    [ "$(yq -r '.on.workflow_call.inputs."use-semgrep".default' "${path}")" = true ]
    [ "$(yq -r '.jobs.* | select(.uses == "$/.github/workflows/sast-scan.yml").uses' "${path}")" = '$/.github/workflows/sast-scan.yml' ]
    [ "$(yq -r '.on.workflow_call.inputs."security-runs-on".default' "${path}")" = ubuntu-slim ]
    # shellcheck disable=SC2016
    [ "$(yq -r '.jobs.* | select(.uses == "$/.github/workflows/sast-scan.yml").with."runs-on"' "${path}")" = '${{ inputs.security-runs-on }}' ]
    # shellcheck disable=SC2016
    [ "$(yq -r '.jobs.* | select(.uses == "$/.github/workflows/sast-scan.yml").with."use-semgrep"' "${path}")" = '${{ inputs.use-semgrep }}' ]
    run ! grep -Fq 'uvx semgrep scan' "${path}"
  done
}

@test "Existing language-specific inclusion patterns are preserved" {
  local workflow path includes
  for workflow in "${WORKFLOWS[@]}"; do
    path="${REPO_ROOT}/.github/workflows/${workflow}"
    includes="$(yq -r '.jobs.* | select(.uses == "$/.github/workflows/sast-scan.yml").with.includes // ""' "${path}")"
    case "${workflow}" in
      python*) [[ "${includes}" == *'*.py'* ]] ;;
      go-*) [[ "${includes}" == *'*.go'* ]] ;;
      typescript*) [[ "${includes}" == *'*.ts'* && "${includes}" == *'*.cjs'* ]] ;;
      html*) [[ "${includes}" == *'*.html'* && "${includes}" == *'*.htm'* ]] ;;
      shell*)
        [ -z "${includes}" ]
        [ "$(yq -r '.jobs."sast-scan".with."sast-file-names"' "${path}")" = "\${{ inputs.file-names }}" ]
        includes="$(yq -r '.on.workflow_call.inputs."file-names".default' "${path}")"
        [[ "${includes}" == *'*.sh'* && "${includes}" == *'*.bats'* ]]
        ;;
      terraform*) [[ "${includes}" == *'*.tf'* && "${includes}" == *'*.hcl'* ]] ;;
      docker*) [[ "${includes}" == *'Dockerfile*'* && "${includes}" == *'*.dockerfile'* ]] ;;
      github-actions*) [[ "${includes}" == *'*.yml'* && "${includes}" == *'*.yaml'* ]] ;;
    esac
  done
}

@test "Shared Semgrep execution fails on scanner errors and respects include patterns" {
  prepare_consumer
  run_semgrep_step "${CONSUMER}" "SEMGREP_INCLUDES=*.sh"$'\n'"*.bats"
  [ "${status}" -eq 0 ]
  mapfile -d '' -t args < "${SEMGREP_ARGS}"
  [ "${args[0]}" = semgrep ]
  [ "${args[1]}" = scan ]
  [[ " ${args[*]} " == *' --config p/default --metrics off --sarif-output '* ]]
  [[ " ${args[*]} " == *' --include *.sh --include *.bats '* ]]
  [ "${args[-2]}" = -- ]
  [ "${args[-1]}" = . ]
  run_semgrep_step "${CONSUMER}" SEMGREP_EXIT_CODE=2
  [ "${status}" -eq 2 ]
}

@test "Semgrep cooldown exclusions require explicit opt-in" {
  prepare_consumer
  run_semgrep_step "${CONSUMER}"
  [ "${status}" -eq 0 ]
  mapfile -d '' -t args < "${SEMGREP_ARGS}"
  [[ " ${args[*]} " != *' --exclude-rule '* ]]

  run_semgrep_step "${CONSUMER}" "SEMGREP_EXCLUDE_COOLDOWN_RULES=true"
  [ "${status}" -eq 0 ]
  mapfile -d '' -t args < "${SEMGREP_ARGS}"
  [ "$(printf '%s\n' "${args[@]}" | grep -c '^--exclude-rule$')" -eq 9 ]
  [[ " ${args[*]} " == *" --exclude-rule package_managers.bun.bun-missing-minimum-release-age.bun-missing-minimum-release-age "* ]]
  [[ " ${args[*]} " == *" --exclude-rule package_managers.dependabot.dependabot-missing-cooldown.dependabot-missing-cooldown "* ]]
  [[ " ${args[*]} " == *" --exclude-rule package_managers.npm.npm-missing-minimum-release-age.npm-missing-minimum-release-age "* ]]
  [[ " ${args[*]} " == *" --exclude-rule package_managers.pnpm.pnpm-missing-minimum-release-age.pnpm-minimum-release-age "* ]]
  [[ " ${args[*]} " == *" --exclude-rule package_managers.poetry.poetry-missing-solver-min-release-age.poetry-missing-solver-min-release-age "* ]]
  [[ " ${args[*]} " == *" --exclude-rule package_managers.renovate.renovate-missing-minimum-release-age.renovate-missing-minimum-release-age "* ]]
  [[ " ${args[*]} " == *" --exclude-rule package_managers.ruby.bundler-gemfile-missing-cooldown.bundler-gemfile-missing-cooldown "* ]]
  [[ " ${args[*]} " == *" --exclude-rule package_managers.uv.uv-missing-dependency-cooldown.uv-missing-dependency-cooldown "* ]]
  [[ " ${args[*]} " == *" --exclude-rule package_managers.yarn.yarn-missing-minimal-age-gate.yarn-missing-minimal-age-gate "* ]]
}

@test "All Semgrep reusable workflows forward the cooldown exclusion input" {
  # shellcheck disable=SC2016
  local forwarded='${{ inputs.semgrep-exclude-cooldown-rules }}'
  [ "$(yq -r '.on.workflow_call.inputs."exclude-cooldown-rules".default' "${SEMGREP_WORKFLOW}")" = false ]
  [ "$(yq -r '.on.workflow_call.inputs."semgrep-exclude-cooldown-rules".default' "${SCAN_WORKFLOW}")" = false ]
  [ "$(yq -r '.jobs."semgrep-scan".with."exclude-cooldown-rules"' "${SCAN_WORKFLOW}")" = "${forwarded}" ]
  for workflow in "${WORKFLOWS[@]}" security-pr.yml; do
    local path="${REPO_ROOT}/.github/workflows/${workflow}"
    [ "$(yq -r '.on.workflow_call.inputs."semgrep-exclude-cooldown-rules".default' "${path}")" = false ]
    [ "$(yq -r '.jobs.* | select(.uses == "$/.github/workflows/sast-scan.yml").with."semgrep-exclude-cooldown-rules"' "${path}")" = "${forwarded}" ]
  done
}

@test "Docker Semgrep handles a single file and a directory with spaces" {
  prepare_consumer
  mkdir -p "${CONSUMER}/docker files"
  touch "${CONSUMER}/docker files/Dockerfile"
  for target in 'docker files/Dockerfile' 'docker files'; do
    run_semgrep_step "${CONSUMER}" "SEMGREP_TARGET=${target}"
    [ "${status}" -eq 0 ]
    mapfile -d '' -t args < "${SEMGREP_ARGS}"
    [ "${args[-2]}" = -- ]
    [ "${args[-1]}" = "${target}" ]
  done
}

@test "Shell Semgrep restricts targets to selected tracked files" {
  prepare_consumer
  run_semgrep_step "${CONSUMER}/nested" \
    "SEMGREP_FILE_NAMES=selected file.sh"
  [ "${status}" -eq 0 ]
  mapfile -d '' -t args < "${SEMGREP_ARGS}"
  [ "${args[-2]}" = -- ]
  [ "${args[-1]}" = 'selected file.sh' ]
  [[ " ${args[*]} " != *unrelated.sh* ]]
}

@test "Shell Semgrep skips unmatched selections and rejects an empty file list" {
  prepare_consumer
  run_semgrep_step "${CONSUMER}" \
    "SEMGREP_FILE_NAMES=missing.sh"
  [ "${status}" -eq 0 ]
  [ ! -e "${SEMGREP_ARGS}" ]
  jq -e '.runs[0].results == []' "${SARIF_FILE}"
  run_semgrep_step "${CONSUMER}" \
    "SEMGREP_FILE_NAMES="$'\n'
  [ "${status}" -eq 1 ]
  [ ! -e "${SEMGREP_ARGS}" ]
  rm "${SARIF_FILE}"
  run_semgrep_step "${CONSUMER}" \
    "SEMGREP_FILE_NAMES=:(glob,literal)*.sh"
  [ "${status}" -eq 128 ]
  [ ! -e "${SEMGREP_ARGS}" ]
  [ ! -e "${SARIF_FILE}" ]
}

@test "Shared Semgrep uses uvx with one-day cooldown and setup-uv caching" {
  run ! grep -q semgrep "${REPO_ROOT}/mise.toml"
  # shellcheck disable=SC2016
  grep -Fq 'uvx "${args[@]}"' "${SEMGREP_WORKFLOW}"
  [ "$(yq -r '.jobs."semgrep-scan".env.UV_EXCLUDE_NEWER' "${SEMGREP_WORKFLOW}")" = "1 day" ]
  [ "$(yq -r '.jobs."semgrep-scan".steps[] | select(.name == "Set up uv for Semgrep") | .with."enable-cache"' "${SEMGREP_WORKFLOW}")" = auto ]
  run ! grep -Fq SEMGREP_VERSION "${SEMGREP_WORKFLOW}"
}
