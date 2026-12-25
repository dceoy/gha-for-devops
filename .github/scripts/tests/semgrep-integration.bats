#!/usr/bin/env bats

bats_require_minimum_version 1.5.0

setup() {
  REPO_ROOT="$(git -C "${BATS_TEST_DIRNAME}" rev-parse --show-toplevel)"
  SCAN_WORKFLOW="${REPO_ROOT}/.github/workflows/sast-scan.yml"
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

@test "All workflows that run Semgrep forward the cooldown exclusion input" {
  # shellcheck disable=SC2016
  local forwarded='${{ inputs.semgrep-exclude-cooldown-rules }}'
  [ "$(yq -r '.on.workflow_call.inputs."semgrep-exclude-cooldown-rules".default' "${SCAN_WORKFLOW}")" = false ]
  [ "$(yq -r '.jobs."semgrep".steps[-1].with."exclude-cooldown-rules"' "${SCAN_WORKFLOW}")" = "${forwarded}" ]
  for workflow in "${WORKFLOWS[@]}" security-scan.yml; do
    local path="${REPO_ROOT}/.github/workflows/${workflow}"
    [ "$(yq -r '.on.workflow_call.inputs."semgrep-exclude-cooldown-rules".default' "${path}")" = false ]
    [ "$(yq -r '.jobs.* | select(.uses == "$/.github/workflows/sast-scan.yml").with."semgrep-exclude-cooldown-rules"' "${path}")" = "${forwarded}" ]
  done
}
