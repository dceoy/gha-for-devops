#!/usr/bin/env bats

bats_require_minimum_version 1.5.0

setup() {
  REPO_ROOT="$(git -C "${BATS_TEST_DIRNAME}" rev-parse --show-toplevel)"
  WORKFLOW="${REPO_ROOT}/.github/workflows/rust-package-lint-and-scan.yml"
  export RUNNER_TEMP="${BATS_TEST_TMPDIR}/runner"
  mkdir -p "${RUNNER_TEMP}" "${BATS_TEST_TMPDIR}/bin"
  export PATH="${BATS_TEST_TMPDIR}/bin:${PATH}"
}

@test "Rust workflow uses pinned actions, mise scanners, and expected runner defaults" {
  [ "$(yq -r '.on.workflow_call.inputs."runs-on".default' "${WORKFLOW}")" = ubuntu-latest ]
  [ "$(yq -r '.on.workflow_call.inputs."security-runs-on".default' "${WORKFLOW}")" = ubuntu-slim ]
  [ "$(yq -r '.on.workflow_call.inputs."use-rustfmt".default' "${WORKFLOW}")" = true ]
  [ "$(yq -r '.on.workflow_call.inputs."use-clippy".default' "${WORKFLOW}")" = true ]
  [ "$(yq -r '.on.workflow_call.inputs."use-cargo-audit".default' "${WORKFLOW}")" = true ]
  [ "$(yq -r '.on.workflow_call.inputs."use-cargo-deny".default' "${WORKFLOW}")" = false ]
  [ "$(yq -r '.jobs."rust-package-lint-and-scan".env.MISE_USE_VERSIONS_HOST_TRACK' "${WORKFLOW}")" = false ]

  local tool
  for tool in CARGO_AUDIT_VERSION CARGO_DENY_VERSION; do
    [[ "$(yq -r ".jobs.\"rust-package-lint-and-scan\".env.${tool}" "${WORKFLOW}")" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
  done

  yq -r '.jobs."rust-package-lint-and-scan".steps[] | select(.name == "Set up Rust toolchain") | .uses' "${WORKFLOW}" \
    | grep -Eq '^dtolnay/rust-toolchain@[a-f0-9]{40}$'
  yq -r '.jobs."rust-package-lint-and-scan".steps[] | select(.name == "Cache Cargo dependencies") | .uses' "${WORKFLOW}" \
    | grep -Eq '^Swatinem/rust-cache@[a-f0-9]{40}$'
  yq -r '.jobs."rust-package-lint-and-scan".steps[] | select(.name == "Set up Rust scanners with mise") | .uses' "${WORKFLOW}" \
    | grep -Eq '^jdx/mise-action@[a-f0-9]{40}$'
  [ "$(yq -r '.jobs."rust-package-lint-and-scan".steps[] | select(.name == "Set up Rust scanners with mise") | .with.cache_key_prefix' "${WORKFLOW}")" = rust-tools-v1 ]
}

# shellcheck disable=SC2016
@test "Cargo steps run the requested toolchain over a caller's toolchain file" {
  local job='.jobs."rust-package-lint-and-scan"' step
  [ "$(yq -r "${job}.steps[] | select(.id == \"rust-toolchain\") | .with.toolchain" "${WORKFLOW}")" = '${{ inputs.rust-toolchain }}' ]
  for step in "Locate Cargo workspace root" "Cache Cargo dependencies" "Check formatting with rustfmt" "Lint with Clippy" "Run cargo-audit" "Run cargo-deny"; do
    [ "$(yq -r "${job}.steps[] | select(.name == \"${step}\") | .env.RUSTUP_TOOLCHAIN" "${WORKFLOW}")" = '${{ steps.rust-toolchain.outputs.name }}' ]
  done
}

@test "Rust scanner mise config writes only enabled pinned tools and rejects invalid versions" {
  local script="${BATS_TEST_TMPDIR}/write-mise.sh"
  yq -r '.jobs."rust-package-lint-and-scan".steps[] | select(.name == "Write pinned Rust scanners mise config") | .run' "${WORKFLOW}" > "${script}"
  local audit_version deny_version
  audit_version="$(yq -r '.jobs."rust-package-lint-and-scan".env.CARGO_AUDIT_VERSION' "${WORKFLOW}")"
  deny_version="$(yq -r '.jobs."rust-package-lint-and-scan".env.CARGO_DENY_VERSION' "${WORKFLOW}")"

  run env CARGO_AUDIT_VERSION="${audit_version}" CARGO_DENY_VERSION="${deny_version}" \
    USE_CARGO_AUDIT=true USE_CARGO_DENY=false bash -euo pipefail "${script}"
  [ "${status}" -eq 0 ]
  printf '[tools]\n"aqua:rustsec/rustsec/cargo-audit" = "%s"\n' "${audit_version}" > "${BATS_TEST_TMPDIR}/expected.toml"
  diff -u "${BATS_TEST_TMPDIR}/expected.toml" "${RUNNER_TEMP}/rust-lint-mise/mise.toml"

  run env CARGO_AUDIT_VERSION="${audit_version}" CARGO_DENY_VERSION="${deny_version}" \
    USE_CARGO_AUDIT=true USE_CARGO_DENY=true bash -euo pipefail "${script}"
  [ "${status}" -eq 0 ]
  printf '[tools]\n"aqua:rustsec/rustsec/cargo-audit" = "%s"\n"aqua:EmbarkStudios/cargo-deny" = "%s"\n' \
    "${audit_version}" "${deny_version}" > "${BATS_TEST_TMPDIR}/expected.toml"
  diff -u "${BATS_TEST_TMPDIR}/expected.toml" "${RUNNER_TEMP}/rust-lint-mise/mise.toml"

  run env CARGO_AUDIT_VERSION="bad-version" CARGO_DENY_VERSION="${deny_version}" \
    USE_CARGO_AUDIT=true USE_CARGO_DENY=false bash -euo pipefail "${script}"
  [ "${status}" -eq 1 ]
}

@test "Clippy step splits clippy-args without shell evaluation" {
  local script="${BATS_TEST_TMPDIR}/clippy.sh"
  yq -r '.jobs."rust-package-lint-and-scan".steps[] | select(.name == "Lint with Clippy") | .run' "${WORKFLOW}" > "${script}"

  export STUB_ARGS="${BATS_TEST_TMPDIR}/cargo-args"
  cat > "${BATS_TEST_TMPDIR}/bin/cargo" << 'SH'
#!/usr/bin/env bash
printf '%s\n' "$@" > "${STUB_ARGS}"
SH
  chmod +x "${BATS_TEST_TMPDIR}/bin/cargo"

  local default_args clippy_args
  default_args="$(yq -r '.on.workflow_call.inputs."clippy-args".default' "${WORKFLOW}")"
  for clippy_args in "${default_args}" $'--all-targets --all-features\n-- -D warnings\n'; do
    run env CLIPPY_ARGS="${clippy_args}" bash -euo pipefail "${script}"
    [ "${status}" -eq 0 ]
    diff -u <(printf '%s\n' clippy --all-targets --all-features -- -D warnings) "${STUB_ARGS}"
  done
}

# shellcheck disable=SC2016
@test "Cache and cargo-audit use the workspace root for a member with only a root lockfile" {
  local job='.jobs."rust-package-lint-and-scan"' root_output='${{ steps.cargo-workspace.outputs.root }}'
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
  [ "$(yq -r "${job}.steps[] | select(.name == \"Run cargo-audit\") | .\"working-directory\"" "${WORKFLOW}")" = "${root_output}" ]
  [ "$(yq -r "${job}.steps[] | select(.name == \"Run cargo-audit\") | .run" "${WORKFLOW}")" = 'cargo audit' ]
  # The lookup must run before the cache step that consumes its output.
  yq -r "${job}.steps[].name" "${WORKFLOW}" | grep -A 1 -Fx 'Locate Cargo workspace root' | grep -Fxq 'Cache Cargo dependencies'
}

@test "Renovate extracts pinned cargo-audit and cargo-deny versions" {
  node --input-type=module - "${REPO_ROOT}" << 'JS'
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
const root = process.argv[2];
const cfg = JSON.parse(readFileSync(`${root}/.github/renovate.json`, 'utf8'));
const workflow = readFileSync(`${root}/.github/workflows/rust-package-lint-and-scan.yml`, 'utf8');
const manager = cfg.customManagers.find(m => m.description === 'Update tool versions declared in GitHub Actions env blocks');
assert.ok(manager);
const matches = [...workflow.matchAll(new RegExp(manager.matchStrings[0], 'g'))];
const auditVersion = workflow.match(/^\s*CARGO_AUDIT_VERSION:\s*(\S+)/m)?.[1];
const denyVersion = workflow.match(/^\s*CARGO_DENY_VERSION:\s*(\S+)/m)?.[1];
assert.ok(matches.some(m => m.groups.datasource === 'crate' && m.groups.depName === 'cargo-audit' && m.groups.currentValue === auditVersion));
assert.ok(matches.some(m => m.groups.datasource === 'github-releases' && m.groups.depName === 'EmbarkStudios/cargo-deny' && m.groups.currentValue === denyVersion));
JS
}
