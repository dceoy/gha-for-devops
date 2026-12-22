#!/usr/bin/env bats

bats_require_minimum_version 1.5.0

setup() {
  REPO_ROOT="$(git -C "${BATS_TEST_DIRNAME}" rev-parse --show-toplevel)"
  WORKFLOW="${REPO_ROOT}/.github/workflows/opengrep-scan.yml"
  OPENGREP_VERSION="$(yq -r '.jobs."opengrep-scan".env.OPENGREP_VERSION' "${WORKFLOW}")"
  export CALL_LOG="${BATS_TEST_TMPDIR}/calls"
  export GITHUB_ENV="${BATS_TEST_TMPDIR}/github-env"
  mkdir -p "${BATS_TEST_TMPDIR}/bin"
  : > "${GITHUB_ENV}"
}

extract_step() {
  STEP_NAME="$1" yq -r '.jobs."opengrep-scan".steps[] | select(.name == strenv(STEP_NAME)) | .run' "${WORKFLOW}" > "${BATS_TEST_TMPDIR}/step.sh"
}

run_install() {
  cat > "${BATS_TEST_TMPDIR}/bin/gh" << 'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${CALL_LOG}"
case "$2" in
  download)
    while (($# > 0)); do
      [[ "$1" == --output ]] && touch "$2"
      shift
    done
    ;;
  verify-asset) exit "${VERIFY_EXIT_CODE:-0}" ;;
esac
SH
  chmod +x "${BATS_TEST_TMPDIR}/bin/gh"
  extract_step "Install Opengrep"
  run env "PATH=${BATS_TEST_TMPDIR}/bin:${PATH}" "RUNNER_TEMP=${BATS_TEST_TMPDIR}" \
    "OPENGREP_VERSION=${OPENGREP_VERSION}" "$@" bash -euo pipefail "${BATS_TEST_TMPDIR}/step.sh"
}

run_scan() {
  cat > "${BATS_TEST_TMPDIR}/bin/opengrep" << 'SH'
#!/usr/bin/env bash
printf '%s\n' "$@" > "${CALL_LOG}"
exit "${OPENGREP_EXIT_CODE:-0}"
SH
  chmod +x "${BATS_TEST_TMPDIR}/bin/opengrep"
  extract_step "Run Opengrep SAST scan"
  run env "OPENGREP_BIN=${BATS_TEST_TMPDIR}/bin/opengrep" OPENGREP_CONFIG=p/default \
    OPENGREP_TARGET=. OPENGREP_INCLUDES= OPENGREP_EXCLUDE_RULES= "$@" \
    bash -euo pipefail "${BATS_TEST_TMPDIR}/step.sh"
}

@test "Opengrep installs the pinned release asset for each runner architecture" {
  [[ "${OPENGREP_VERSION}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]
  local arch asset
  while read -r arch asset; do
    rm -f "${CALL_LOG}"
    run_install RUNNER_OS=Linux "RUNNER_ARCH=${arch}"
    [ "${status}" -eq 0 ]
    grep -Fq "release download ${OPENGREP_VERSION} --repo opengrep/opengrep --pattern ${asset} " "${CALL_LOG}"
    grep -Fxq "release verify-asset ${OPENGREP_VERSION} ${BATS_TEST_TMPDIR}/${asset} --repo opengrep/opengrep" "${CALL_LOG}"
    [ -x "${BATS_TEST_TMPDIR}/${asset}" ]
    [ "$(tail -n 1 "${GITHUB_ENV}")" = "OPENGREP_BIN=${BATS_TEST_TMPDIR}/${asset}" ]
  done << 'CASES'
X64 opengrep_linux_x86
ARM64 opengrep_linux_aarch64
CASES
}

@test "Opengrep is not exported when attestation verification fails or the runner is unsupported" {
  local case_env
  for case_env in "VERIFY_EXIT_CODE=1 RUNNER_OS=Linux RUNNER_ARCH=X64" "RUNNER_OS=macOS RUNNER_ARCH=ARM64"; do
    # shellcheck disable=SC2086
    run_install ${case_env}
    [ "${status}" -eq 1 ]
    [ ! -s "${GITHUB_ENV}" ]
  done
}

@test "Opengrep forwards rule sources, includes, and rule exclusions as separate arguments" {
  run_scan "OPENGREP_CONFIG=p/default"$'\n'"rules dir/custom.yml" "OPENGREP_INCLUDES=*.py"$'\n\n'"*.go" \
    "OPENGREP_EXCLUDE_RULES=noisy-rule" "OPENGREP_TARGET=src dir"
  [ "${status}" -eq 0 ]
  diff "${CALL_LOG}" - << 'ARGS'
scan
--error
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
src dir
ARGS
}

@test "Opengrep preserves finding and execution failure exit codes" {
  local code
  for code in 0 1 2 7; do
    run_scan "OPENGREP_EXIT_CODE=${code}"
    [ "${status}" -eq "${code}" ]
  done
}

@test "Opengrep rejects an empty rule configuration" {
  run_scan OPENGREP_CONFIG=
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"produced no entries"* ]]
  [ ! -e "${CALL_LOG}" ]
}
