#!/usr/bin/env bats

bats_require_minimum_version 1.5.0

setup() {
  REPO_ROOT="$(git -C "${BATS_TEST_DIRNAME}" rev-parse --show-toplevel)"
  WORKFLOW="${REPO_ROOT}/.github/workflows/rust-package-test.yml"
  mkdir -p "${BATS_TEST_TMPDIR}/bin"
  export PATH="${BATS_TEST_TMPDIR}/bin:${PATH}"
}

@test "Rust test workflow uses pinned actions, least-privilege permissions, and expected defaults" {
  local job='.jobs."rust-package-test"'
  [ "$(yq -r '.on.workflow_call.inputs."package-path".default' "${WORKFLOW}")" = . ]
  [ "$(yq -r '.on.workflow_call.inputs."rust-toolchain".default' "${WORKFLOW}")" = stable ]
  [ "$(yq -r '.on.workflow_call.inputs."enable-cache".default' "${WORKFLOW}")" = true ]
  [ "$(yq -r '.on.workflow_call.inputs."test-args".default' "${WORKFLOW}")" = --all-features ]
  [ "$(yq -r '.on.workflow_call.inputs."runs-on".default' "${WORKFLOW}")" = ubuntu-latest ]
  [ "$(yq -r '.on.workflow_call.inputs."timeout-minutes".default' "${WORKFLOW}")" = 30 ]
  [ "$(yq -o=json -I=0 '.permissions' "${WORKFLOW}")" = '{}' ]
  [ "$(yq -o=json -I=0 "${job}.permissions" "${WORKFLOW}")" = '{"contents":"read"}' ]

  yq -r "${job}.steps[] | select(.name == \"Checkout repository\") | .uses" "${WORKFLOW}" \
    | grep -Eq '^actions/checkout@[a-f0-9]{40}$'
  yq -r "${job}.steps[] | select(.name == \"Set up Rust toolchain\") | .uses" "${WORKFLOW}" \
    | grep -Eq '^dtolnay/rust-toolchain@[a-f0-9]{40}$'
  yq -r "${job}.steps[] | select(.name == \"Cache Cargo dependencies\") | .uses" "${WORKFLOW}" \
    | grep -Eq '^Swatinem/rust-cache@[a-f0-9]{40}$'
}

# shellcheck disable=SC2016
@test "Cargo steps run the requested toolchain over a caller's toolchain file" {
  local job='.jobs."rust-package-test"' step
  [ "$(yq -r "${job}.steps[] | select(.id == \"rust-toolchain\") | .with.toolchain" "${WORKFLOW}")" = '${{ inputs.rust-toolchain }}' ]
  for step in "Locate Cargo workspace root" "Cache Cargo dependencies" "Run tests with cargo test"; do
    [ "$(yq -r "${job}.steps[] | select(.name == \"${step}\") | .env.RUSTUP_TOOLCHAIN" "${WORKFLOW}")" = '${{ steps.rust-toolchain.outputs.name }}' ]
  done
}

# shellcheck disable=SC2016
@test "Cache uses the workspace root for a member crate" {
  local job='.jobs."rust-package-test"' root_output='${{ steps.cargo-workspace.outputs.root }}'
  local script="${BATS_TEST_TMPDIR}/locate-workspace.sh" workspace="${BATS_TEST_TMPDIR}/work space"
  yq -r "${job}.steps[] | select(.id == \"cargo-workspace\") | .run" "${WORKFLOW}" > "${script}"
  mkdir -p "${workspace}/crates/api"
  touch "${workspace}/Cargo.toml" "${workspace}/Cargo.lock" "${workspace}/crates/api/Cargo.toml"

  export WORKSPACE_MANIFEST="${workspace}/Cargo.toml"
  cat > "${BATS_TEST_TMPDIR}/bin/cargo" << 'SH'
#!/usr/bin/env bash
[[ "$*" == 'locate-project --workspace --message-format plain' ]] || exit 2
printf '%s\n' "${WORKSPACE_MANIFEST}"
SH
  chmod +x "${BATS_TEST_TMPDIR}/bin/cargo"

  cd "${workspace}/crates/api"
  run env GITHUB_OUTPUT="${BATS_TEST_TMPDIR}/output" bash -euo pipefail "${script}"
  [ "${status}" -eq 0 ]
  [ "$(cat "${BATS_TEST_TMPDIR}/output")" = "root=${workspace}" ]

  [ "$(yq -r "${job}.steps[] | select(.name == \"Locate Cargo workspace root\") | .\"working-directory\"" "${WORKFLOW}")" = '${{ inputs.package-path }}' ]
  [ "$(yq -r "${job}.steps[] | select(.name == \"Cache Cargo dependencies\") | .with.workspaces" "${WORKFLOW}")" = "${root_output}" ]
  yq -r "${job}.steps[].name" "${WORKFLOW}" | grep -A 1 -Fx 'Locate Cargo workspace root' | grep -Fxq 'Cache Cargo dependencies'
}

@test "Cargo test step splits single-line, multiline, and empty test-args without shell evaluation" {
  local script="${BATS_TEST_TMPDIR}/test.sh"
  yq -r '.jobs."rust-package-test".steps[] | select(.name == "Run tests with cargo test") | .run' "${WORKFLOW}" > "${script}"

  export STUB_ARGS="${BATS_TEST_TMPDIR}/cargo-args"
  cat > "${BATS_TEST_TMPDIR}/bin/cargo" << 'SH'
#!/usr/bin/env bash
printf '%s\n' "$@" > "${STUB_ARGS}"
SH
  chmod +x "${BATS_TEST_TMPDIR}/bin/cargo"

  local default_args
  default_args="$(yq -r '.on.workflow_call.inputs."test-args".default' "${WORKFLOW}")"
  run env TEST_ARGS="${default_args}" bash -euo pipefail "${script}"
  [ "${status}" -eq 0 ]
  diff -u <(printf '%s\n' test --all-features) "${STUB_ARGS}"

  run env TEST_ARGS=$'--workspace --all-features\n-- --nocapture\n' bash -euo pipefail "${script}"
  [ "${status}" -eq 0 ]
  diff -u <(printf '%s\n' test --workspace --all-features -- --nocapture) "${STUB_ARGS}"

  local empty_args
  for empty_args in "" "   "; do
    run env TEST_ARGS="${empty_args}" bash -euo pipefail "${script}"
    [ "${status}" -eq 0 ]
    diff -u <(printf '%s\n' test) "${STUB_ARGS}"
  done
}
