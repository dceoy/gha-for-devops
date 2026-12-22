#!/usr/bin/env bats
# shellcheck disable=SC2016,SC2030,SC2031  # Bats @test runs in isolated subshells

bats_require_minimum_version 1.5.0

setup() {
  REPO_ROOT="$(git -C "$BATS_TEST_DIRNAME" rev-parse --show-toplevel)"
  SCAN="$REPO_ROOT/.github/workflows/syft-grype-scan.yml"
}

@test "Syft and Grype use one inventory with read-only permissions" {
  [ "$(yq -r '.permissions | length' "$SCAN")" = 0 ]
  [ "$(yq -r '.jobs."syft-grype-scan".permissions.contents' "$SCAN")" = read ]
  [ "$(yq -r '.jobs."syft-grype-scan".strategy."fail-fast"' "$SCAN")" = false ]
  [ "$(yq -r '.on.workflow_call.inputs."grype-fail-on".default' "$SCAN")" = high ]
  [ "$(yq -r '.on.workflow_call.inputs."grype-only-fixed".default' "$SCAN")" = true ]
  [ "$(yq -r '.on.workflow_call.inputs."sbom-artifact-name".default' "$SCAN")" = null ]
  [ "$(yq -r '[.jobs."syft-grype-scan".steps[] | select(.name == "Generate Syft SBOM")] | length' "$SCAN")" = 1 ]
  [ "$(yq -r '[.jobs."syft-grype-scan".steps[] | select(.name == "Scan SBOM with Grype")] | length' "$SCAN")" = 1 ]
  grep -Fq 'syft-json=' "$SCAN"
  grep -Fq 'cyclonedx-json=' "$SCAN"
  grep -Fq '"sbom:${SBOM}"' "$SCAN"
}

@test "Existing security and Docker workflows keep Grype optional" {
  for name in source-security-scan container-security docker-lint-and-scan docker-build-and-push docker-buildx-bake docker-build-with-multi-targets docker-pull-from-aws docker-save-and-terraform-deploy-to-aws; do
    workflow="$REPO_ROOT/.github/workflows/$name.yml"
    [ "$(yq -r '.on.workflow_call.inputs."use-syft-grype".default' "$workflow")" = false ]
    [ "$(yq -r '.on.workflow_call.inputs."grype-only-fixed".default' "$workflow")" = true ]
  done
  [ "$(yq -r '.jobs."syft-grype-scan".uses' "$REPO_ROOT/.github/workflows/source-security-scan.yml")" = '$/.github/workflows/syft-grype-scan.yml' ]
  [ "$(yq -r '.jobs."syft-grype-scan".uses' "$REPO_ROOT/.github/workflows/container-security.yml")" = '$/.github/workflows/syft-grype-scan.yml' ]
}

@test "Build and Bake security jobs depend on completed image builds" {
  [ "$(yq -r '.jobs."syft-grype-scan".needs' "$REPO_ROOT/.github/workflows/docker-build-and-push.yml")" = docker-build-and-push ]
  [ "$(yq -r '.jobs."syft-grype-scan".needs' "$REPO_ROOT/.github/workflows/docker-buildx-bake.yml")" = docker-buildx-bake ]
}

@test "All scan output paths stay within the runner temporary directory" {
  paths="$(yq -o json '.jobs."syft-grype-scan".steps' "$SCAN" | jq -r ' .[] | (if (.uses // "" | test("^actions/(upload|download)-artifact@")) then (.with.path // "") else "" end), (.env.IMAGE_TAR // ""), (.env.SBOM // ""), (.env.CYCLONEDX // ""), (.env.REPORT // "") | select(. != "")')"
  [ "$(wc -l <<< "$paths")" -eq 9 ]
  while IFS= read -r path; do
    [[ "$path" == '${{ runner.temp }}/'* ]]
  done <<< "$paths"
}

@test "Grype workflow writes reports without downloading a vulnerability database" {
  mkdir -p "${BATS_TEST_TMPDIR}/stub-bin"
  export SBOM="${BATS_TEST_TMPDIR}/sbom.json"
  export REPORT="${BATS_TEST_TMPDIR}/grype.json"
  export FAIL_ON='' ONLY_FIXED=true
  export GITHUB_STEP_SUMMARY="${BATS_TEST_TMPDIR}/summary"
  export GITHUB_OUTPUT="${BATS_TEST_TMPDIR}/output"
  printf '{"artifacts":[]}\n' > "${SBOM}"
  cat > "${BATS_TEST_TMPDIR}/stub-bin/grype" << 'SH'
#!/usr/bin/env bash
set -euo pipefail
[[ "$1" == "sbom:${SBOM}" ]]
shift
[[ " $* " == *' --only-fixed '* ]]
while (( $# )); do
  if [[ "$1" == --file ]]; then
    printf '{"matches":[]}\n' > "$2"
    exit 0
  fi
  shift
done
exit 1
SH
  chmod +x "${BATS_TEST_TMPDIR}/stub-bin/grype"
  PATH="${BATS_TEST_TMPDIR}/stub-bin:${PATH}" bash -euo pipefail -c "$(yq -r '.jobs."syft-grype-scan".steps[] | select(.name == "Scan SBOM with Grype") | .run' "$SCAN")"
  jq -e '.matches | type == "array"' "${REPORT}"
  grep -Fxq 'exit-code=0' "${GITHUB_OUTPUT}"
}

@test "Scanner caches refresh DB versions and save before the severity gate" {
  local steps
  steps="$(yq -o=json '.jobs."syft-grype-scan".steps' "$SCAN")"
  [ "$(jq -r '.[] | select(.name == "Set up mise") | .env.MISE_CEILING_PATHS' <<< "$steps")" = '${{ runner.temp }}' ]
  [ "$(jq -r '.[] | select(.name == "Set up mise") | .env.MISE_TRUSTED_CONFIG_PATHS' <<< "$steps")" = '${{ runner.temp }}' ]
  [ "$(jq -r '.[] | select(.name == "Set up mise") | .with.working_directory' <<< "$steps")" = '${{ runner.temp }}/syft-grype-mise' ]
  [ "$(jq -r '.[] | select(.name == "Set up mise") | .with.add_shims_to_path' <<< "$steps")" = false ]
  # `env` must stay enabled so the action exports tool bin dirs to GITHUB_PATH.
  [ "$(jq -r '.[] | select(.name == "Set up mise") | .with.env' <<< "$steps")" = null ]
  [ "$(jq -r '.[] | select(.name == "Set up mise") | .with.cache' <<< "$steps")" = true ]
  [ "$(jq -r '.[] | select(.name == "Set up mise") | .with.cache_key_prefix' <<< "$steps")" = syft-grype-tools-v2 ]
  [ "$(jq -r '.[] | select(.name == "Set up mise") | .with.cache_save_post // false' <<< "$steps")" = false ]
  [ "$(jq -r '.[] | select(.name == "Set up mise") | .with.mise_toml' <<< "$steps")" = null ]
  # The pinned action writes `mise_toml` to the caller checkout, so the config
  # is planted in the trusted directory by a preceding step instead.
  local syft_version grype_version
  syft_version="$(yq -r '.jobs."syft-grype-scan".env.SYFT_VERSION' "$SCAN")"
  grype_version="$(yq -r '.jobs."syft-grype-scan".env.GRYPE_VERSION' "$SCAN")"
  jq -r '.[] | select(.name == "Write pinned Syft and Grype mise config") | .run' <<< "$steps" \
    > "${BATS_TEST_TMPDIR}/write-config.sh"
  run env "RUNNER_TEMP=${BATS_TEST_TMPDIR}/runner-temp" \
    "SYFT_VERSION=${syft_version}" "GRYPE_VERSION=${grype_version}" \
    bash -euo pipefail "${BATS_TEST_TMPDIR}/write-config.sh"
  [ "${status}" -eq 0 ]
  printf '[tools]\nsyft = "%s"\ngrype = "%s"\n' "${syft_version}" "${grype_version}" \
    > "${BATS_TEST_TMPDIR}/expected-mise.toml"
  diff -u "${BATS_TEST_TMPDIR}/expected-mise.toml" \
    "${BATS_TEST_TMPDIR}/runner-temp/syft-grype-mise/mise.toml"
  [ "$(jq -r '.[] | select(.name == "Restore Grype vulnerability database") | .with.path' <<< "$steps")" = '${{ runner.temp }}/grype-db' ]
  [ "$(jq -r '.[] | select(.name == "Save Grype vulnerability database") | .with.key' <<< "$steps")" = '${{ steps.grype-db-cache.outputs.cache-primary-key }}' ]
  [ "$(jq -r '.[] | select(.name == "Restore Grype vulnerability database") | .with.key' <<< "$steps")" = 'grype-db-${{ runner.os }}-${{ runner.arch }}-${{ env.GRYPE_VERSION }}-${{ steps.grype-db-date.outputs.slot }}' ]
  [ "$(jq -r '.[] | select(.name == "Save Grype vulnerability database") | .if' <<< "$steps")" = "steps.grype.outcome == 'success' && steps.grype-db-cache.outputs.cache-hit != 'true'" ]
  [[ "$(jq -r '.[] | select(.name == "Set Grype database cache period") | .run' <<< "$steps")" == *'10#$(date -u +%H) / 2'* ]]
  [ "$(jq -r '.[] | select(.name == "Scan SBOM with Grype") | .env.GRYPE_DB_CACHE_DIR' <<< "$steps")" = '${{ runner.temp }}/grype-db' ]
  [ "$(yq -r '.jobs."syft-grype-scan".env.GRYPE_DB_AUTO_UPDATE' "$SCAN")" = null ]
  local scan_index save_index enforce_index
  scan_index="$(jq -r 'to_entries[] | select(.value.name == "Scan SBOM with Grype") | .key' <<< "$steps")"
  save_index="$(jq -r 'to_entries[] | select(.value.name == "Save Grype vulnerability database") | .key' <<< "$steps")"
  enforce_index="$(jq -r 'to_entries[] | select(.value.name == "Enforce Grype policy") | .key' <<< "$steps")"
  ((scan_index < save_index && save_index < enforce_index))
}

# bats test_tags=e2e
@test "Filesystem workflow executes real Syft and Grype and produces valid reports" {
  export RUNNER_TEMP="$BATS_TEST_TMPDIR/runner temp"
  mkdir -p "$RUNNER_TEMP" "$BATS_TEST_TMPDIR/source"
  printf '%s\n' 'scan-smoke-fixture==1.0.0' > "$BATS_TEST_TMPDIR/source/requirements.txt"
  command -v syft > /dev/null
  command -v grype > /dev/null
  export SCAN_TYPE=filesystem SCAN_REF="$BATS_TEST_TMPDIR/source"
  export SYFT_CHECK_FOR_APP_UPDATE=false GRYPE_CHECK_FOR_APP_UPDATE=false
  export GITHUB_STEP_SUMMARY="$RUNNER_TEMP/summary" GITHUB_OUTPUT="$RUNNER_TEMP/output"
  export SBOM CYCLONEDX REPORT
  SBOM="$(yq -r '.jobs."syft-grype-scan".steps[] | select(.name == "Generate Syft SBOM") | .env.SBOM' "$SCAN")"
  CYCLONEDX="$(yq -r '.jobs."syft-grype-scan".steps[] | select(.name == "Generate Syft SBOM") | .env.CYCLONEDX' "$SCAN")"
  REPORT="$(yq -r '.jobs."syft-grype-scan".steps[] | select(.name == "Scan SBOM with Grype") | .env.REPORT' "$SCAN")"
  SBOM="${SBOM//'${{ runner.temp }}'/$RUNNER_TEMP}"
  CYCLONEDX="${CYCLONEDX//'${{ runner.temp }}'/$RUNNER_TEMP}"
  REPORT="${REPORT//'${{ runner.temp }}'/$RUNNER_TEMP}"
  bash -euo pipefail -c "$(yq -r '.jobs."syft-grype-scan".steps[] | select(.name == "Generate Syft SBOM") | .run' "$SCAN")"
  jq -e '.artifacts | any(.name == "scan-smoke-fixture")' "$SBOM"
  jq -e '.bomFormat == "CycloneDX"' "$CYCLONEDX"
  export FAIL_ON='' ONLY_FIXED=true
  bash -euo pipefail -c "$(yq -r '.jobs."syft-grype-scan".steps[] | select(.name == "Scan SBOM with Grype") | .run' "$SCAN")"
  jq -e '.matches | type == "array"' "$REPORT"
  grep -Fxq 'exit-code=0' "$GITHUB_OUTPUT"
  export EXIT_CODE=0
  bash -euo pipefail -c "$(yq -r '.jobs."syft-grype-scan".steps[] | select(.name == "Enforce Grype policy") | .run' "$SCAN")"
}
