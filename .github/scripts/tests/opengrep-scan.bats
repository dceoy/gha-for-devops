#!/usr/bin/env bats

bats_require_minimum_version 1.5.0

setup() {
  REPO_ROOT="$(git -C "${BATS_TEST_DIRNAME}" rev-parse --show-toplevel)"
  WORKFLOW="${REPO_ROOT}/.github/workflows/opengrep.yml"
  OPENGREP_VERSION="$(yq -r '.jobs."opengrep-scan".env.OPENGREP_VERSION' "${WORKFLOW}")"
  export CALL_LOG="${BATS_TEST_TMPDIR}/calls"
  mkdir -p "${BATS_TEST_TMPDIR}/bin"
}

extract_step() {
  STEP_NAME="$1" yq -r '.jobs."opengrep-scan".steps[] | select(.name == strenv(STEP_NAME)) | .run' "${WORKFLOW}" > "${BATS_TEST_TMPDIR}/step.sh"
}

run_scan() {
  cat > "${BATS_TEST_TMPDIR}/bin/opengrep" << 'SH'
#!/usr/bin/env bash
printf '%s\n' "$@" > "${CALL_LOG}"
exit "${OPENGREP_EXIT_CODE:-0}"
SH
  chmod +x "${BATS_TEST_TMPDIR}/bin/opengrep"
  extract_step "Run Opengrep SAST scan"
  run env "PATH=${BATS_TEST_TMPDIR}/bin:${PATH}" SARIF_FILE=opengrep.sarif OPENGREP_CONFIG=p/default \
    OPENGREP_TARGET=. OPENGREP_INCLUDES= OPENGREP_EXCLUDE_RULES= OPENGREP_FILE_NAMES= "$@" \
    bash -euo pipefail "${BATS_TEST_TMPDIR}/step.sh"
}

@test "Opengrep is installed by mise outside the checkout with explicit Linux platform assets" {
  local step='.jobs."opengrep-scan".steps[] | select(.name == "Set up Opengrep with mise")'
  [[ "${OPENGREP_VERSION}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]
  # The mise version is unpinned: mise-action's default is used as-is.
  [ "$(yq -r '.jobs."opengrep-scan".env.MISE_VERSION' "${WORKFLOW}")" = null ]
  [[ "$(yq -r "${step} | .uses" "${WORKFLOW}")" =~ ^jdx/mise-action@[a-f0-9]{40}$ ]]
  [ "$(yq -r "${step} | .env.MISE_CEILING_PATHS" "${WORKFLOW}")" = "\${{ runner.temp }}" ]
  [ "$(yq -r "${step} | .env.MISE_TRUSTED_CONFIG_PATHS" "${WORKFLOW}")" = "\${{ runner.temp }}" ]
  [ "$(yq -r "${step} | .with.version" "${WORKFLOW}")" = null ]
  [ "$(yq -r "${step} | .with.auto_update" "${WORKFLOW}")" = null ]
  [ "$(yq -r "${step} | .with.working_directory" "${WORKFLOW}")" = "\${{ runner.temp }}/opengrep-mise" ]
  [ "$(yq -r "${step} | .with.add_shims_to_path" "${WORKFLOW}")" = false ]
  [ "$(yq -r "${step} | .with.cache" "${WORKFLOW}")" = true ]
  [ "$(yq -r "${step} | .with.cache_key_prefix" "${WORKFLOW}")" = opengrep-v1 ]

  extract_step "Write pinned Opengrep mise config"
  run env "RUNNER_TEMP=${BATS_TEST_TMPDIR}/runner-temp" "OPENGREP_VERSION=${OPENGREP_VERSION}" \
    bash -euo pipefail "${BATS_TEST_TMPDIR}/step.sh"
  [ "${status}" -eq 0 ]
  local mise_toml="${BATS_TEST_TMPDIR}/runner-temp/opengrep-mise/mise.toml"
  [ -f "${mise_toml}" ]
  grep -Fxq '[tools."github:opengrep/opengrep"]' "${mise_toml}"
  grep -Fxq "version = \"${OPENGREP_VERSION}\"" "${mise_toml}"
  grep -Fxq 'rename_exe = "opengrep"' "${mise_toml}"
  grep -Fq 'linux-x64 = { asset_pattern = "opengrep_linux_x86" }' "${mise_toml}"
  grep -Fq 'linux-arm64 = { asset_pattern = "opengrep_linux_aarch64" }' "${mise_toml}"
}

@test "Opengrep rejects invalid version strings before writing mise config" {
  extract_step "Write pinned Opengrep mise config"
  run env "RUNNER_TEMP=${BATS_TEST_TMPDIR}/runner-temp" "OPENGREP_VERSION=v2.2.0;id" \
    bash -euo pipefail "${BATS_TEST_TMPDIR}/step.sh"
  [ "${status}" -eq 1 ]
  [ ! -e "${BATS_TEST_TMPDIR}/runner-temp/opengrep-mise/mise.toml" ]
}

@test "Opengrep forwards rule sources, includes, and rule exclusions as separate arguments" {
  run_scan "OPENGREP_CONFIG=p/default"$'\n'"rules dir/custom.yml" "OPENGREP_INCLUDES=*.py"$'\n\n'"*.go" \
    "OPENGREP_EXCLUDE_RULES=noisy-rule" "OPENGREP_TARGET=src dir"
  [ "${status}" -eq 0 ]
  diff "${CALL_LOG}" - << 'ARGS'
scan
--sarif-output
opengrep.sarif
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

@test "Opengrep preserves execution failure exit codes" {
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

@test "Opengrep resolves file-names as git pathspecs" {
  cd "${BATS_TEST_TMPDIR}" || return
  mkdir -p repo/bin repo/vendor
  cd repo || return
  git init --quiet
  touch "bin/a b.sh" vendor/v.sh
  git add .
  run_scan "OPENGREP_FILE_NAMES=*.sh"$'\n'":!:vendor/**"
  [ "${status}" -eq 0 ]
  [ "$(tail -n 2 "${CALL_LOG}")" = "--"$'\n'"bin/a b.sh" ]
  rm "${CALL_LOG}"
  run_scan "OPENGREP_FILE_NAMES=*.py"
  [ "${status}" -eq 0 ]
  [ ! -e "${CALL_LOG}" ]
  jq -e '.runs[0].results == []' opengrep.sarif
  run_scan "OPENGREP_FILE_NAMES="$'\n'
  [ "${status}" -eq 1 ]
  [ ! -e "${CALL_LOG}" ]
  rm opengrep.sarif
  run_scan "OPENGREP_FILE_NAMES=:(glob,literal)*.sh"
  [ "${status}" -eq 128 ]
  [ ! -e "${CALL_LOG}" ]
  [ ! -e opengrep.sarif ]
}
