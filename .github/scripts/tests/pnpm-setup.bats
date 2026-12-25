#!/usr/bin/env bats

bats_require_minimum_version 1.5.0

setup() {
  REPO_ROOT="$(cd "${BATS_TEST_DIRNAME}/../../.." && pwd)"
  WORKFLOWS="${REPO_ROOT}/.github/workflows"
  FIXTURES="${REPO_ROOT}/.github/fixtures/pnpm"
}

pnpm_setup_value() {
  local workflow="$1" key="$2"
  yq -r \
    ".jobs.*.steps[] | select(.uses | test(\"^pnpm/setup@\")) | .with.${key}" \
    "${workflow}"
}

pnpm_config_workflows() {
  local workflow
  while IFS= read -r workflow; do
    [[ "$(yq -r '.jobs.*.steps[] | select(.id == "pnpm-config") | .id' "${workflow}")" == pnpm-config ]] && printf '%s\n' "${workflow}"
  done < <(grep -rl --include='*.yml' 'pnpm/setup@' "${WORKFLOWS}")
}

@test "pnpm version defaults to package.json in every exposed input" {
  local count=0
  while IFS= read -r workflow; do
    run yq -r '.on.workflow_call.inputs.pnpm-version.default' "${workflow}"
    [ "${status}" -eq 0 ]
    [ "${output}" = "" ]
    count=$((count + 1))
  done < <(grep -rl --include='*.yml' '^      pnpm-version:$' "${WORKFLOWS}")
  [ "${count}" -gt 0 ]
}

@test "CI-only pnpm setup declares its pnpm version without installing packages" {
  local workflow="${WORKFLOWS}/ci.yml"
  run pnpm_setup_value "${workflow}" version
  [ "${status}" -eq 0 ]
  [ "${output}" = "12" ]
  run pnpm_setup_value "${workflow}" install
  [ "${status}" -eq 0 ]
  [ "${output}" = "false" ]
}

@test "standalone pnpm tool workflows use pnpm 12 and the requested Node.js version" {
  local workflow
  for workflow in \
    "${WORKFLOWS}/json-schema-validation.yml" \
    "${WORKFLOWS}/markdown-format-and-pr.yml" \
    "${WORKFLOWS}/markdown-lint.yml"; do
    run pnpm_setup_value "${workflow}" version
    [ "${status}" -eq 0 ]
    [ "${output}" = "12" ]
    run pnpm_setup_value "${workflow}" runtime
    [ "${status}" -eq 0 ]
    [ "${output}" = "node@\${{ inputs.node-version }}" ]
    run pnpm_setup_value "${workflow}" install
    [ "${status}" -eq 0 ]
    [ "${output}" = "false" ]
    run yq -r '.jobs.*.steps[] | select(.uses | test("^actions/setup-node@")) | .uses' "${workflow}"
    [ "${status}" -eq 0 ]
    [ -z "${output}" ]
  done
}

@test "Bats workflow uses latest uv and pnpm with minimum release age" {
  local workflow="${WORKFLOWS}/bats-test.yml"

  run yq -r '.env.UV_EXCLUDE_NEWER' "${workflow}"
  [ "${status}" -eq 0 ]
  [ "${output}" = "1 day" ]

  run grep -F 'npm_config_min_release_age:' "${workflow}"
  [ "${status}" -ne 0 ]

  run yq -r '.env.NPM_CONFIG_MIN_RELEASE_AGE' "${workflow}"
  [ "${status}" -eq 0 ]
  [ "${output}" = "1" ]

  run yq -r '.env.PNPM_CONFIG_MINIMUM_RELEASE_AGE' "${workflow}"
  [ "${status}" -eq 0 ]
  [ "${output}" = "1440" ]

  run yq -r '.jobs.*.steps[] | select(.uses | test("^astral-sh/setup-uv@")) | .with.version' "${workflow}"
  [ "${status}" -eq 0 ]
  [ "${output}" = "latest" ]

  run pnpm_setup_value "${workflow}" version
  [ "${status}" -eq 0 ]
  [ "${output}" = "latest" ]
}

@test "root pnpm project resolves the root package.json" {
  run pnpm_setup_value "${WORKFLOWS}/bats-test.yml" working-directory
  [ "${status}" -eq 0 ]
  [ "${output}" = "." ]
}

@test "nested pnpm projects resolve package.json from package-path" {
  local count=0
  while IFS= read -r workflow; do
    [[ "${workflow}" == */bats-test.yml ]] && continue
    run pnpm_setup_value "${workflow}" working-directory
    [ "${status}" -eq 0 ]
    [ "${output}" = "\${{ inputs.package-path }}" ]
    count=$((count + 1))
  done < <(pnpm_config_workflows)
  [ "${count}" -gt 0 ]
}

@test "Bats runtime selection prefers manifest declarations and validates them" {
  local script fixture expected
  script="$(yq -r '.jobs."bats-test".steps[] | select(.id == "pnpm-config") | .run' "${WORKFLOWS}/bats-test.yml")"
  mkdir -p "${BATS_TEST_TMPDIR}/runtime"
  while IFS='|' read -r fixture expected; do
    printf '%s\n' "${fixture}" > "${BATS_TEST_TMPDIR}/runtime/package.json"
    : > "${BATS_TEST_TMPDIR}/runtime/output"
    run bash -euo pipefail -c 'cd "$1"; export NODE_VERSION=latest GITHUB_OUTPUT="$1/output"; eval "$2"' -- "${BATS_TEST_TMPDIR}/runtime" "${script}"
    [ "${status}" -eq 0 ]
    [ "$(cat "${BATS_TEST_TMPDIR}/runtime/output")" = "node-version=${expected}" ]
  done << 'CASES'
{}|latest
{"engines":{"node":"^22"}}|^22
{"devEngines":{"runtime":{"name":"node","version":"24.4.0"}},"engines":{"node":"22"}}|24.4.0
{"devEngines":{"runtime":[{"name":"bun","version":"1"},{"name":"node","version":"^24"}]}}|^24
CASES
  printf '%s\n' '{"devEngines":{"runtime":{"name":"node","version":""}}}' > "${BATS_TEST_TMPDIR}/runtime/package.json"
  run bash -euo pipefail -c 'cd "$1"; export NODE_VERSION=latest GITHUB_OUTPUT="$1/output"; eval "$2"' -- "${BATS_TEST_TMPDIR}/runtime" "${script}"
  [ "${status}" -ne 0 ]
  rm "${BATS_TEST_TMPDIR}/runtime/package.json"
  : > "${BATS_TEST_TMPDIR}/runtime/output"
  run bash -euo pipefail -c 'cd "$1"; export NODE_VERSION=latest GITHUB_OUTPUT="$1/output"; eval "$2"' -- "${BATS_TEST_TMPDIR}/runtime" "${script}"
  [ "${status}" -eq 0 ]
  [ "$(cat "${BATS_TEST_TMPDIR}/runtime/output")" = "node-version=latest" ]
}

@test "Bats pnpm cache reuses only entries scoped to the same salt" {
  local workflow="${WORKFLOWS}/bats-test.yml" key restore_keys
  key="$(yq -r '.jobs."bats-test".steps[] | select(.name == "Cache salted pnpm store") | .with.key' "${workflow}")"
  restore_keys="$(yq -r '.jobs."bats-test".steps[] | select(.name == "Cache salted pnpm store") | .with.restore-keys' "${workflow}")"
  # shellcheck disable=SC2016
  [[ "${key}" == *'${{ inputs.cache-salt }}'* ]]
  # shellcheck disable=SC2016
  [[ "${restore_keys}" == *'${{ inputs.cache-salt }}-' ]]
  run yq -r '.jobs."bats-test".steps[] | select(.name == "Cache salted pnpm store") | .if' "${workflow}"
  [ "${status}" -eq 0 ]
  [ "${output}" = "inputs.enable-cache && inputs.cache-salt != ''" ]
}

@test "language runtimes are installed only through pnpm and uv" {
  run grep -rlE --include='*.yml' 'uses: (actions/setup-(node|python)|pnpm/action-setup)@' "${WORKFLOWS}"
  [ "${status}" -eq 1 ]
}

@test "Node.js version input overrides the version pnpm/setup reads from the project" {
  local workflow count=0
  while IFS= read -r workflow; do
    [[ "${workflow}" == */bats-test.yml ]] && continue
    [ "$(yq -r '.on.workflow_call.inputs.node-version.default' "${workflow}")" = "" ]
    [ "$(pnpm_setup_value "${workflow}" runtime)" = "\${{ inputs.node-version && format('node@{0}', inputs.node-version) || 'node' }}" ]
    count=$((count + 1))
  done < <(pnpm_config_workflows)
  [ "${count}" -eq 4 ]
}

@test "pnpm configuration selects the lockfile and the pnpm version" {
  local workflow script manifest files input lockfile version count=0
  local project="${BATS_TEST_TMPDIR}/project"
  while IFS= read -r workflow; do
    [[ "${workflow}" == */bats-test.yml ]] && continue
    script="$(yq -r '.jobs.*.steps[] | select(.id == "pnpm-config") | .run' "${workflow}")"
    while IFS='|' read -r manifest files input lockfile version; do
      rm -rf "${project}"
      mkdir "${project}"
      if [[ "${manifest}" == '{'* ]]; then
        printf '%s\n' "${manifest}" > "${project}/package.json"
      else
        cp "${FIXTURES}/${manifest}/package.json" "${project}/"
      fi
      # shellcheck disable=SC2086
      [[ -z "${files}" ]] || (cd "${project}" && touch ${files})
      # shellcheck disable=SC2016
      run env PACKAGE_PATH=app PNPM_VERSION="${input}" GITHUB_OUTPUT="${project}/output" \
        bash -euo pipefail -c 'cd "$1"; eval "$2"' -- "${project}" "${script}"
      if [[ "${version}" == error ]]; then
        [ "${status}" -ne 0 ]
        continue
      fi
      [ "${status}" -eq 0 ]
      [ "$(cat "${project}/output")" = "lockfile=${lockfile}"$'\n'"pnpm-version=${version}" ]
    done << 'CASES'
no-version-source||||latest
no-version-source|pnpm-lock.yaml package-lock.json||app/pnpm-lock.yaml|latest
no-version-source|package-lock.json|12.0.0|app/package-lock.json|12.0.0
no-version-source|yarn.lock|||error
root|pnpm-lock.yaml||app/pnpm-lock.yaml|
devengines-nested-property-precedes|pnpm-lock.yaml||app/pnpm-lock.yaml|
{"packageManager":"npm@11.0.0"}|package-lock.json||app/package-lock.json|latest
{"devEngines":{"packageManager":{"name":"npm"}}}||||latest
{"devEngines":{"packageManager":[{"name":"npm"},{"name":"pnpm","version":"^12"}]}}||||
CASES
    count=$((count + 1))
  done < <(pnpm_config_workflows)
  [ "${count}" -eq 4 ]
}

@test "TypeScript formatting keeps generated pnpm files out of projects without a pnpm lockfile" {
  local script project="${BATS_TEST_TMPDIR}/format"
  script="$(yq -r '.jobs.*.steps[] | select(.name == "Install dependencies") | .run' "${WORKFLOWS}/typescript-package-format-and-pr.yml")"
  mkdir "${project}"
  cd "${project}"
  git init -q
  printf '{}\n' > package.json
  touch package-lock.json
  echo pnpm-lock.yaml > .gitignore
  git add .
  git -c user.name=test -c user.email=test@example.com commit -qm init
  # shellcheck disable=SC2016
  run env GITHUB_ENV=/dev/null ADDITIONAL_NPM_PACKAGES='' USE_OXLINT=true USE_OXFMT=true USE_BIOME=true bash -euo pipefail -c '
    pnpm() {
      printf "%s\n" "pnpm $*"
      touch pnpm-lock.yaml pnpm-workspace.yaml
      [[ "$1" != add ]] || printf "{\"changed\":true}\n" > package.json
    }
    eval "$1"' -- "${script}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *'pnpm import'*'pnpm install'*'pnpm add --ignore-workspace-root-check --save-dev typescript oxlint oxlint-tsgolint oxfmt @biomejs/biome'* ]]
  [ -z "$(git status --porcelain --ignored)" ]
}
