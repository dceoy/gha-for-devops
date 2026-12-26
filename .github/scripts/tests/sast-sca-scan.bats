#!/usr/bin/env bats

bats_require_minimum_version 1.5.0

setup() {
  REPO_ROOT="$(git -C "${BATS_TEST_DIRNAME}" rev-parse --show-toplevel)"
  SAST_WORKFLOW="${REPO_ROOT}/.github/workflows/sast-scan.yml"
  SCA_WORKFLOW="${REPO_ROOT}/.github/workflows/sca-scan.yml"
  OSV_WORKFLOW="${REPO_ROOT}/.github/workflows/osv-scanner.yml"
  OWASP_WORKFLOW="${REPO_ROOT}/.github/workflows/owasp-dep-scan.yml"
  OSV_VERSION="$(yq -r '.jobs."osv-scanner-scan".env.OSV_SCANNER_VERSION' "${OSV_WORKFLOW}")"
  OSV_SCRIPT="${BATS_TEST_TMPDIR}/osv.sh"
  yq -r '.jobs."osv-scanner-scan".steps[] | select(.id == "osv") | .run' "${OSV_WORKFLOW}" > "${OSV_SCRIPT}"
}

prepare_osv_stub() {
  export OSV_ARGS="${BATS_TEST_TMPDIR}/osv-args"
  mkdir -p "${BATS_TEST_TMPDIR}/stub-bin"
  cat > "${BATS_TEST_TMPDIR}/stub-bin/osv-scanner" << 'SH'
#!/usr/bin/env bash
printf '%s\0' "$@" > "${OSV_ARGS}"
exit "${OSV_EXIT_CODE:-0}"
SH
  chmod +x "${BATS_TEST_TMPDIR}/stub-bin/osv-scanner"
}

run_osv_scan() {
  local target="$1"
  local requirements="${2:-}"
  shift 2 || :
  cd "${BATS_TEST_TMPDIR}" || return
  # Keep the stub-bin on PATH even when callers pass their own PATH= override
  # ahead of the extra env args (e.g. the docker stub in the image tests).
  local -a extra_env=()
  local -a passthrough=()
  local arg
  for arg in "$@"; do
    case "${arg}" in
      PATH=*) extra_env+=("PATH=${BATS_TEST_TMPDIR}/stub-bin:${arg#PATH=}") ;;
      *) passthrough+=("${arg}") ;;
    esac
  done
  run env "PATH=${BATS_TEST_TMPDIR}/stub-bin:${PATH}" \
    "SCAN_PATH=${target}" "REQUIREMENTS_TXT_PATH=${requirements}" \
    "GITHUB_WORKSPACE=${BATS_TEST_TMPDIR}" \
    "${passthrough[@]}" "${extra_env[@]}" bash -euo pipefail "${OSV_SCRIPT}"
}

@test "OSV-Scanner is installed by mise outside the checkout and run directly" {
  local step='.jobs."osv-scanner-scan".steps[] | select(.name == "Set up mise")'
  [[ "${OSV_VERSION}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
  # The mise version is unpinned: mise-action's default is used as-is.
  [ "$(yq -r '.jobs."osv-scanner-scan".env.MISE_VERSION' "${OSV_WORKFLOW}")" = null ]
  [[ "$(yq -r "${step} | .uses" "${OSV_WORKFLOW}")" =~ ^jdx/mise-action@[a-f0-9]{40}$ ]]
  [ "$(yq -r "${step} | .env.MISE_CEILING_PATHS" "${OSV_WORKFLOW}")" = "\${{ runner.temp }}" ]
  [ "$(yq -r "${step} | .env.MISE_TRUSTED_CONFIG_PATHS" "${OSV_WORKFLOW}")" = "\${{ runner.temp }}" ]
  [ "$(yq -r "${step} | .with.version" "${OSV_WORKFLOW}")" = null ]
  [ "$(yq -r "${step} | .with.auto_update" "${OSV_WORKFLOW}")" = null ]
  [ "$(yq -r "${step} | .with.working_directory" "${OSV_WORKFLOW}")" = "\${{ runner.temp }}/osv-scanner-mise" ]
  [ "$(yq -r "${step} | .with.add_shims_to_path" "${OSV_WORKFLOW}")" = false ]
  # `env` must stay enabled so the action exports tool bin dirs to GITHUB_PATH.
  [ "$(yq -r "${step} | .with.env" "${OSV_WORKFLOW}")" = null ]
  [ "$(yq -r "${step} | .with.mise_toml" "${OSV_WORKFLOW}")" = null ]
  # The pinned action writes `mise_toml` to the caller checkout, so the config
  # is planted in the trusted directory by a preceding step instead.
  local write_step='.jobs."osv-scanner-scan".steps[] | select(.name == "Write pinned OSV-Scanner mise config")'
  yq -r "${write_step} | .run" "${OSV_WORKFLOW}" > "${BATS_TEST_TMPDIR}/write-config.sh"
  run env "RUNNER_TEMP=${BATS_TEST_TMPDIR}/runner-temp" "OSV_SCANNER_VERSION=${OSV_VERSION}" \
    bash -euo pipefail "${BATS_TEST_TMPDIR}/write-config.sh"
  [ "${status}" -eq 0 ]
  printf '[tools]\n"aqua:google/osv-scanner" = "%s"\n' "${OSV_VERSION}" \
    > "${BATS_TEST_TMPDIR}/expected-mise.toml"
  diff -u "${BATS_TEST_TMPDIR}/expected-mise.toml" \
    "${BATS_TEST_TMPDIR}/runner-temp/osv-scanner-mise/mise.toml"
  run ! grep -Fq 'mise exec' "${OSV_WORKFLOW}"
  run ! grep -Fq 'checksum=' "${OSV_WORKFLOW}"
}

@test "OSV binary cache is saved before security scanning" {
  local steps
  steps="$(yq -o=json '.jobs."osv-scanner-scan".steps' "${OSV_WORKFLOW}")"
  [ "$(jq -r '.[] | select(.name == "Set up mise") | .with.cache' <<< "${steps}")" = true ]
  [ "$(jq -r '.[] | select(.name == "Set up mise") | .with.cache_key_prefix' <<< "${steps}")" = osv-scanner-tools-v2 ]
  [ "$(jq -r '.[] | select(.name == "Set up mise") | .with.cache_save_post // false' <<< "${steps}")" = false ]
  local mise_index scan_index
  mise_index="$(jq -r 'to_entries[] | select(.value.name == "Set up mise") | .key' <<< "${steps}")"
  scan_index="$(jq -r 'to_entries[] | select(.value.name == "Run OSV-Scanner") | .key' <<< "${steps}")"
  ((mise_index < scan_index))
}

@test "Renovate extracts the pinned OSV-Scanner version and no mise version is pinned" {
  node --input-type=module - "${REPO_ROOT}" << 'JS'
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
const root = process.argv[2];
const cfg = JSON.parse(readFileSync(`${root}/.github/renovate.json`, 'utf8'));
const workflow = readFileSync(`${root}/.github/workflows/osv-scanner.yml`, 'utf8');
const manager = cfg.customManagers.find(m => m.description === 'Update tool versions declared in GitHub Actions env blocks');
assert.ok(manager);
const matches = [...workflow.matchAll(new RegExp(manager.matchStrings[0], 'g'))];
const version = workflow.match(/^\s*OSV_SCANNER_VERSION:\s*(\S+)/m)?.[1];
assert.match(version ?? '', /^\d+(?:\.\d+){2}$/);
assert.ok(matches.some(m => m.groups.depName === 'google/osv-scanner' && m.groups.currentValue === version), 'google/osv-scanner');
// The mise version is unpinned: Renovate must not track a MISE_VERSION any
// more, so no `jdx/mise` dependency is extracted from this workflow.
assert.equal(workflow.match(/^\s*MISE_VERSION:\s*(\S+)/m), null);
assert.ok(!matches.some(m => m.groups.depName === 'jdx/mise'), 'jdx/mise');
JS
}

@test "The SCA workflow delegates OSV-Scanner, Trivy, Syft/Grype, and OWASP dep-scan to reusable workflows" {
  [ "$(yq -r '.on.workflow_call.inputs."runs-on".default' "$SCA_WORKFLOW")" = ubuntu-slim ]
  [ "$(yq -r '.jobs."osv-scanner".uses' "$SCA_WORKFLOW")" = '$/.github/workflows/osv-scanner.yml' ]
  [ "$(yq -r '.jobs."osv-scanner".if' "$SCA_WORKFLOW")" = inputs.use-osv-scanner ]
  [ "$(yq -r '.jobs."osv-scanner".with."runs-on"' "$SCA_WORKFLOW")" = "\${{ inputs.runs-on }}" ]
  [ "$(yq -r '.jobs."trivy".uses' "$SCA_WORKFLOW")" = '$/.github/workflows/trivy.yml' ]
  [ "$(yq -r '.jobs."trivy".with."scan-type"' "$SCA_WORKFLOW")" = filesystem ]
  [ "$(yq -r '.jobs."trivy".with."report-format"' "$SCA_WORKFLOW")" = sarif ]
  [ "$(yq -r '.jobs."owasp-dep-scan".uses' "$SCA_WORKFLOW")" = '$/.github/workflows/owasp-dep-scan.yml' ]
  [ "$(yq -r '.jobs."owasp-dep-scan".if' "$SCA_WORKFLOW")" = inputs.use-owasp-dep-scan ]
  [ "$(yq -r '.jobs."owasp-dep-scan".with."package-path"' "$SCA_WORKFLOW")" = "\${{ inputs.package-path }}" ]
  [ "$(yq -r '.jobs."owasp-dep-scan".with."report-artifact-name"' "$SCA_WORKFLOW")" = "\${{ inputs.owasp-dep-scan-report-artifact-name }}" ]
  [ "$(yq -r '.on.workflow_call.inputs."use-osv-scanner".default' "$SCA_WORKFLOW")" = true ]
  [ "$(yq -r '.on.workflow_call.inputs."use-trivy".default' "$SCA_WORKFLOW")" = true ]
  [ "$(yq -r '.on.workflow_call.inputs."trivy-exit-code".default' "$SCA_WORKFLOW")" = 1 ]
  [ "$(yq -r '.on.workflow_call.inputs."use-owasp-dep-scan".default' "$SCA_WORKFLOW")" = false ]
  run ! test -e "${REPO_ROOT}/.github/workflows/dep-scan.yml"
  [ -f "${OWASP_WORKFLOW}" ]
  local osv_input osv_expr
  for osv_input in package-path requirements-txt runs-on; do
    osv_expr="$(yq -r ".jobs.\"osv-scanner\".with.\"${osv_input}\"" "$SCA_WORKFLOW")"
    case "${osv_input}" in
      runs-on) [ "${osv_expr}" = "\${{ inputs.runs-on }}" ] ;;
      *) [ "${osv_expr}" = "\${{ inputs.${osv_input} }}" ] ;;
    esac
  done
  [ "$(yq -r '.jobs."owasp-dep-scan".permissions.contents' "${OWASP_WORKFLOW}")" = read ]
  [ "$(yq -r '.on.workflow_call.inputs."runs-on".default' "${OSV_WORKFLOW}")" = ubuntu-slim ]
  [ "$(yq -r '.jobs."osv-scanner-scan".runs-on' "${OSV_WORKFLOW}")" = "\${{ inputs.runs-on }}" ]
  [ "$(yq -r '.jobs."osv-scanner-scan".permissions.contents' "${OSV_WORKFLOW}")" = read ]
  grep -Fq "osv-scanner \"\${args[@]}\"" "${OSV_WORKFLOW}"
  [[ "$(yq -r '.jobs."osv-scanner-scan".steps[] | select(.name == "Set up Go for call analysis") | .uses' "${OSV_WORKFLOW}")" =~ ^actions/setup-go@[a-f0-9]{40}$ ]]
  [ "$(yq -r '.jobs."osv-scanner-scan".steps[] | select(.name == "Set up Go for call analysis") | .with."go-version"' "${OSV_WORKFLOW}")" = stable ]
  [ "$(yq -r '.jobs."osv-scanner-scan".steps[] | select(.name == "Set up Go for call analysis") | .with.cache' "${OSV_WORKFLOW}")" = false ]
  local setup_index scan_index
  setup_index="$(yq -r '.jobs."osv-scanner-scan".steps | to_entries[] | select(.value.name == "Set up Go for call analysis") | .key' "${OSV_WORKFLOW}")"
  scan_index="$(yq -r '.jobs."osv-scanner-scan".steps | to_entries[] | select(.value.id == "osv") | .key' "${OSV_WORKFLOW}")"
  [ "${setup_index}" -lt "${scan_index}" ]
  run ! grep -Fq 'OSV_IMAGE:' "${OSV_WORKFLOW}"
  run ! grep -Fq 'aquasecurity/trivy-action@' "$SCA_WORKFLOW"
}

@test "SAST workflow enables every scanner by default and runs each through the action" {
  local job scanner inputs
  for job in semgrep opengrep bearer sonarqube trivy-misconfig; do
    [ "$(yq -r ".on.workflow_call.inputs.\"use-${job}\".default" "${SAST_WORKFLOW}")" = true ]
    [ "$(yq -r ".jobs.\"${job}\".if" "${SAST_WORKFLOW}")" = "inputs.use-${job}" ]
    [ "$(yq -o=json -I=0 ".jobs.\"${job}\".permissions" "${SAST_WORKFLOW}")" = '{"contents":"read","security-events":"write","pull-requests":"write"}' ]
  done
  while read -r job scanner inputs; do
    [ "$(yq -r ".jobs.\"${job}\".\"runs-on\"" "${SAST_WORKFLOW}")" = "\${{ inputs.runs-on }}" ]
    [ "$(yq -r ".jobs.\"${job}\".steps[-1].uses" "${SAST_WORKFLOW}")" = '$/.github/actions/sast' ]
    [ "$(yq -r ".jobs.\"${job}\".steps[-1].with | to_entries | map(.key + \"=\" + (.value | sub(\"^.*inputs\.\", \"\") | sub(\" }}\", \"\"))) | join(\" \")" "${SAST_WORKFLOW}")" \
      = "scanner=${scanner} path=package-path ${inputs} fail-on=sast-fail-on report-to=sast-report-to scan-id=sast-scan-id" ]
  done << 'JOBS'
semgrep semgrep includes=includes file-names=sast-file-names exclude-cooldown-rules=semgrep-exclude-cooldown-rules
opengrep opengrep config=opengrep-config includes=includes file-names=sast-file-names exclude-rules=opengrep-exclude-rules
bearer bearer languages=bearer-languages
trivy-misconfig trivy config=trivy-misconfig-config languages=trivy-misconfig-scanners
JOBS
}

@test "The action knows every input that the workflows pass" {
  local file inputs
  inputs="$(yq -o=json '.inputs | keys' "${REPO_ROOT}/.github/actions/sast/action.yml")"
  for file in sast-scan sonarqube; do
    yq -o=json '[.jobs[].steps[]? | select(.uses == "$/.github/actions/sast") | .with | keys] | flatten' "${REPO_ROOT}/.github/workflows/${file}.yml" \
      | jq -e --argjson inputs "${inputs}" 'length > 0 and . - $inputs == []'
  done
}

@test "SAST workflow forwards every SonarQube input and secret" {
  local input caller_input callee="${REPO_ROOT}/.github/workflows/sonarqube.yml"
  while IFS= read -r input; do
    case "${input}" in
      package-path | includes) caller_input="${input}" ;;
      fail-on | report-to | scan-id) caller_input="sast-${input}" ;;
      *) caller_input="sonarqube-${input}" ;;
    esac
    [ "$(yq -r ".jobs.sonarqube.with.\"${input}\"" "${SAST_WORKFLOW}")" = "\${{ inputs.${caller_input} }}" ]
    [ "$(yq -r ".on.workflow_call.inputs.\"${caller_input}\".default" "${SAST_WORKFLOW}")" = "$(yq -r ".on.workflow_call.inputs.\"${input}\".default" "${callee}")" ]
  done < <(yq -r '.on.workflow_call.inputs | keys | .[]' "${callee}")
  for input in SONAR_TOKEN SONAR_ROOT_CERT; do
    [ "$(yq -r ".on.workflow_call.secrets.${input}.required" "${callee}")" = false ]
    [ "$(yq -r ".on.workflow_call.secrets.${input}.required" "${SAST_WORKFLOW}")" = false ]
    [ "$(yq -r ".jobs.sonarqube.secrets.${input}" "${SAST_WORKFLOW}")" = "\${{ secrets.${input} }}" ]
  done
}

@test "Renovate tracks the versions that the SAST action declares in its steps" {
  node --input-type=module - "${REPO_ROOT}" << 'JS'
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
const root = process.argv[2];
const file = '.github/actions/sast/action.yml';
const action = readFileSync(`${root}/${file}`, 'utf8');
const found = JSON.parse(readFileSync(`${root}/.github/renovate.json`, 'utf8')).customManagers
  .filter(m => (m.fileMatch ?? m.managerFilePatterns).some(p => new RegExp(p.replace(/^\/(.*)\/$/, '$1')).test(file)))
  .flatMap(m => [...action.matchAll(new RegExp(m.matchStrings[0], 'g'))].map(x => x.groups.depName));
assert.deepEqual(found.sort(), ['Bearer/bearer', 'Bearer/bearer-rules', 'opengrep/opengrep', 'reviewdog/reviewdog', 'sonarqube']);
JS
}

@test "Every workflow that forwards sast-report-to also declares and forwards sast-scan-id" {
  local file count=0
  while IFS= read -r file; do
    count=$((count + 1))
    yq -o=json '.' "${file}" | jq -e '
      (.on.workflow_call.inputs["sast-scan-id"] | .type == "string" and .default == null)
      and ([.jobs[] | select(.with | has("sast-report-to")?) | .with["sast-scan-id"]] | length > 0 and all(. == "${{ inputs.sast-scan-id }}"))'
  done < <(grep -lF "sast-report-to: \${{ inputs.sast-report-to }}" "${REPO_ROOT}"/.github/workflows/*.yml)
  [ "${count}" -gt 0 ]
}

@test "Language lint workflows run the SAST scanners that support their files and expose no input for the others" {
  local file name tool supported language count=0
  for file in "${REPO_ROOT}"/.github/workflows/{*-lint-and-scan,shell-lint}.yml; do
    count=$((count + 1))
    name="${file##*/}"
    [ "$(yq -r '.jobs."sast-scan".uses' "${file}")" = '$/.github/workflows/sast-scan.yml' ]
    [ "$(yq -o=json -I=0 '.jobs."sast-scan".permissions' "${file}")" = '{"contents":"read","security-events":"write","pull-requests":"write"}' ]
    [ "$(yq -r '.jobs."sast-scan".with."sast-fail-on"' "${file}")" = "\${{ inputs.sast-fail-on }}" ]
    [ "$(yq -r '.on.workflow_call.inputs."sast-fail-on".default' "${file}")" = error ]
    [ "$(yq -r '.jobs."sast-scan".with."sast-report-to"' "${file}")" = "\${{ inputs.sast-report-to }}" ]
    [ "$(yq -r '.on.workflow_call.inputs."sast-report-to".default' "${file}")" = auto ]
    [ "$(yq -r '.jobs."sast-scan".with."sast-scan-id"' "${file}")" = "\${{ inputs.sast-scan-id }}" ]
    [ "$(yq -r '.on.workflow_call.inputs."sast-scan-id".default' "${file}")" = null ]
    for tool in semgrep opengrep bearer sonarqube trivy-misconfig; do
      supported=true
      # SonarQube Community Build has no shell or GitHub Actions analyzer and no Go security rules.
      if [[ "${tool}/${name}" =~ ^sonarqube/(shell-lint|github-actions-lint-and-scan|go-package-lint-and-scan)\.yml$ ]]; then
        supported=false
      fi
      if [[ "${tool}" == bearer ]]; then
        language="$(yq -r '.jobs."sast-scan".with."bearer-languages"' "${file}")"
        case "${name}" in
          python-*) [ "${language}" = python ] ;;
          typescript-*) [ "${language}" = javascript ] ;;
          go-*) [ "${language}" = go ] ;;
          *) supported=false ;;
        esac
      fi
      if [[ "${tool}" == trivy-misconfig && ! "${name}" =~ ^(docker|terraform)- ]]; then
        supported=false
      fi
      [ "$(yq -r ".on.workflow_call.inputs | has(\"use-${tool}\")" "${file}")" = "${supported}" ]
      if [[ "${supported}" == true ]]; then
        [ "$(yq -r ".on.workflow_call.inputs.\"use-${tool}\".default" "${file}")" = true ]
        [ "$(yq -r ".jobs.\"sast-scan\".with.\"use-${tool}\"" "${file}")" = "\${{ inputs.use-${tool} }}" ]
        [[ "$(yq -r '.jobs."sast-scan".if' "${file}")" == *"inputs.use-${tool}"* ]]
      else
        [ "$(yq -r ".jobs.\"sast-scan\".with.\"use-${tool}\"" "${file}")" = false ]
      fi
    done
    if [[ "$(yq -r '.on.workflow_call.inputs | has("use-trivy")' "${file}")" == true ]]; then
      [ "$(yq -r '.jobs."sca-scan".uses' "${file}")" = '$/.github/workflows/sca-scan.yml' ]
      [ "$(yq -r '.jobs."sca-scan".with."use-trivy"' "${file}")" = "\${{ inputs.use-trivy }}" ]
    fi
    if [[ "$(yq -r '.on.workflow_call.inputs | has("use-checkov")' "${file}")" == true ]]; then
      [ "$(yq -r '.jobs."checkov".if' "${file}")" = inputs.use-checkov ]
      [ "$(yq -r '.jobs."checkov".uses' "${file}")" = '$/.github/workflows/checkov.yml' ]
    fi
  done
  [ "${count}" -eq 8 ]
}

@test "Trivy scans misconfigurations as SAST and leaves them out of SCA" {
  local entry workflow scanner file
  [ "$(yq -r '.on.workflow_call.inputs."trivy-scanners".default' "${SCA_WORKFLOW}")" = vuln,secret ]
  for entry in docker-lint-and-scan:dockerfile terraform-lint-and-scan:terraform aws-cloudformation-lint:cloudformation ansible-lint:ansible; do
    IFS=: read -r workflow scanner <<< "${entry}"
    file="${REPO_ROOT}/.github/workflows/${workflow}.yml"
    [ "$(yq -r '.on.workflow_call.inputs."use-trivy-misconfig".default' "${file}")" = true ]
    [ "$(yq -r '.jobs."sast-scan".with."trivy-misconfig-scanners"' "${file}")" = "${scanner}" ]
    [[ "$(yq -r '.on.workflow_call.inputs."trivy-scanners".default' "${file}")" != *misconfig* ]]
  done
  for file in aws-cloudformation-lint ansible-lint; do
    [ "$(yq -r '.jobs."sast-scan".with | [."use-semgrep", ."use-opengrep", ."use-bearer", ."use-sonarqube"] | any' "${REPO_ROOT}/.github/workflows/${file}.yml")" = false ]
  done
  for file in docker-build-and-push docker-buildx-bake docker-build-with-multi-targets docker-save-and-terraform-deploy-to-aws; do
    [ "$(yq -r '.on.workflow_call.inputs."sast-fail-on".default' "${REPO_ROOT}/.github/workflows/${file}.yml")" = error ]
    grep -Fq "sast-fail-on: \${{ inputs.sast-fail-on }}" "${REPO_ROOT}/.github/workflows/${file}.yml"
    [ "$(yq -r '.on.workflow_call.inputs."sast-report-to".default' "${REPO_ROOT}/.github/workflows/${file}.yml")" = auto ]
    grep -Fq "sast-report-to: \${{ inputs.sast-report-to }}" "${REPO_ROOT}/.github/workflows/${file}.yml"
  done
  for file in docker-build-and-push docker-buildx-bake docker-build-with-multi-targets; do
    [ "$(yq -r '.jobs."docker-lint-and-scan".with | has("trivy-scanners")' "${REPO_ROOT}/.github/workflows/${file}.yml")" = false ]
  done
}

@test "Every job that calls a workflow of this repository grants the permissions its jobs declare" {
  local file
  for file in "${REPO_ROOT}"/.github/workflows/*.yml; do
    yq -o=json '.' "${file}" | jq -c --arg name "${file##*/}" '{($name): .}'
  done | jq -s -r '
    def level: {none: 0, read: 1, write: 2}[. // "none"];
    add as $workflows
    | [$workflows | to_entries[] | .key as $caller | .value.permissions as $default | .value.jobs | to_entries[]
        | .key as $job | (.value.permissions // $default // {}) as $granted
        | (.value.uses // "" | capture("^\\$/\\.github/workflows/(?<name>.+)$").name) as $callee
        | $workflows[$callee] | .permissions as $callee_default | .jobs | to_entries[]
        | .key as $nested | (.value.permissions // $callee_default // {}) | to_entries[]
        | select((.value | level) > ($granted[.key] | level))
        | "\($caller) job \($job) lacks \(.key): \(.value) for \($callee) job \($nested)"]
    | unique[]' > "${BATS_TEST_TMPDIR}/missing"
  cat "${BATS_TEST_TMPDIR}/missing"
  [ ! -s "${BATS_TEST_TMPDIR}/missing" ]
}

@test "OWASP dep-scan trusted-event guard accepts only branches, schedules, and dispatches" {
  # github.ref_name is 'main' for both the default branch and a tag named
  # 'main'; only the branch form must be trusted for containerized scans.
  # GitHub expression string comparisons are case-insensitive, so a branch
  # named 'Main' would also pass the expression guard; the shell step before
  # checkout must therefore require the exact, case-sensitive ref.
  local cond verify_run
  cond="$(yq -r '.jobs."owasp-dep-scan".if' "${OWASP_WORKFLOW}")"
  [[ "${cond}" == *"github.event_name == 'push'"* ]]
  [[ "${cond}" == *"github.ref_type == 'branch'"* ]]
  [[ "${cond}" == *"github.ref_name == github.event.repository.default_branch"* ]]

  verify_run="$(yq -r '.jobs."owasp-dep-scan".steps[] | select(.name == "Verify trusted ref") | .run' "${OWASP_WORKFLOW}")"
  [[ -n "${verify_run}" ]]
  [[ "${verify_run}" == *"refs/heads/"* ]]
  local verify_index checkout_index
  verify_index="$(yq -r '.jobs."owasp-dep-scan".steps | to_entries[] | select(.value.name == "Verify trusted ref") | .key' "${OWASP_WORKFLOW}")"
  checkout_index="$(yq -r '.jobs."owasp-dep-scan".steps | to_entries[] | select(.value.name == "Checkout repository") | .key' "${OWASP_WORKFLOW}")"
  [ "${verify_index}" -lt "${checkout_index}" ]

  # GitHub compares expression strings case-insensitively; model that here by
  # lowercasing both sides of each == comparison so the simulation stays
  # faithful (a case-sensitive simulation would hide the 'Main' bypass).
  evaluate_guard() {
    local event_name="$1" ref_name="$2" ref_type="$3" default_branch="$4"
    local expr="${cond}"
    local lowered_ref_name="${ref_name,,}" lowered_default_branch="${default_branch,,}"
    local lowered_event_name="${event_name,,}" lowered_ref_type="${ref_type,,}"
    expr="${expr//github.event.repository.default_branch/\"${lowered_default_branch}\"}"
    expr="${expr//github.event_name/\"${lowered_event_name}\"}"
    expr="${expr//github.ref_type/\"${lowered_ref_type}\"}"
    expr="${expr//github.ref_name/\"${lowered_ref_name}\"}"
    expr="${expr//==/=}"
    expr="${expr//&&/-a}"
    expr="${expr//||/-o}"
    expr="${expr//(/\\( }"
    expr="${expr//)/ \\)}"
    if eval "[ ${expr} ]"; then
      echo true
    else
      echo false
    fi
  }

  # The shell guard is case-sensitive: only an exact refs/heads/<default>
  # push passes; every other push fails closed before checkout.
  evaluate_verify() {
    local event_name="$1" ref="$2" ref_type="$3" default_branch="$4"
    if env EVENT_NAME="${event_name}" REF="${ref}" REF_TYPE="${ref_type}" \
      DEFAULT_BRANCH="${default_branch}" bash -euo pipefail -c "${verify_run}" > /dev/null 2>&1; then
      echo true
    else
      echo false
    fi
  }

  # Expression guard passes the exact default branch and (case-insensitively)
  # the case-variant branch; the shell guard below is what rejects the latter.
  [ "$(evaluate_guard push main branch main)" = true ]
  [ "$(evaluate_guard push Main branch main)" = true ]
  [ "$(evaluate_guard push main tag main)" = false ]
  [ "$(evaluate_guard push v1.2.3 tag main)" = false ]
  [ "$(evaluate_guard push feature-x branch main)" = false ]
  [ "$(evaluate_guard pull_request main branch main)" = false ]
  [ "$(evaluate_guard schedule main branch main)" = true ]
  [ "$(evaluate_guard workflow_dispatch main branch main)" = true ]

  [ "$(evaluate_verify push refs/heads/main branch main)" = true ]
  [ "$(evaluate_verify push refs/heads/Main branch main)" = false ]
  [ "$(evaluate_verify push refs/tags/main tag main)" = false ]
  [ "$(evaluate_verify push refs/heads/feature-x branch main)" = false ]
  [ "$(evaluate_verify schedule refs/heads/main branch main)" = true ]
  [ "$(evaluate_verify workflow_dispatch refs/heads/feature-x branch main)" = true ]
}

@test "Package lint workflows delegate optional scans to the shared SCA workflow" {
  for name in go python typescript html; do
    case "${name}" in
      go) file=go-package-lint-and-scan.yml ;;
      python) file=python-package-lint-and-scan.yml ;;
      typescript) file=typescript-package-lint-and-scan.yml ;;
      html) file=html-lint-and-scan.yml ;;
    esac
    path="${REPO_ROOT}/.github/workflows/${file}"
    [ "$(yq -r '.on.workflow_call.inputs."use-osv-scanner".default' "${path}")" = false ]
    [ "$(yq -r '.on.workflow_call.inputs."use-trivy".default' "${path}")" = true ]
    [ "$(yq -r '.jobs.* | select(.uses == "$/.github/workflows/sca-scan.yml") | .uses' "${path}")" = '$/.github/workflows/sca-scan.yml' ]
    ! grep -Fq 'OSV_SCANNER_VERSION' "${path}"
    ! grep -Fq 'aquasecurity/trivy-action@' "${path}"
  done
}

@test "OSV scans arbitrary ecosystems and preserves the target as one argument" {
  prepare_osv_stub
  local target="${BATS_TEST_TMPDIR}/other ecosystems"
  mkdir -p "${target}/nested"
  touch "${target}/pom.xml" "${target}/nested/packages.lock.json" \
    "${target}/renv.lock" "${target}/nested/bom.cdx.json"
  run_osv_scan "${target}" ""
  [ "${status}" -eq 0 ]
  mapfile -d '' -t args < "${OSV_ARGS}"
  [ "${args[-1]}" = "${target}" ]
  [ "${args[-2]}" = --include-git-root ]
  [ "${args[-3]}" = --recursive ]
  [ "${args[-4]}" = source ]
  [ "${args[-5]}" = scan ]
}

@test "OSV accepts workspace-relative scan paths" {
  prepare_osv_stub
  mkdir -p "${BATS_TEST_TMPDIR}/relative package"
  run_osv_scan "relative package" ""
  [ "${status}" -eq 0 ]
  mapfile -d '' -t args < "${OSV_ARGS}"
  [ "${args[-1]}" = "relative package" ]
}

@test "OSV handles an empty directory without failing on no dependencies" {
  prepare_osv_stub
  local target="${BATS_TEST_TMPDIR}/empty"
  mkdir -p "${target}"
  run_osv_scan "${target}" "" OSV_EXIT_CODE=128
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"no dependencies"* ]]
  mapfile -d '' -t args < "${OSV_ARGS}"
  [ "${args[-1]}" = "${target}" ]
}

@test "OSV preserves nested custom requirements paths containing spaces" {
  prepare_osv_stub
  local target="${BATS_TEST_TMPDIR}/nested package"
  local file="requirements/prod requirements.txt"
  mkdir -p "${target}/requirements"
  touch "${target}/${file}"
  run_osv_scan "${target}" "${file}"
  [ "${status}" -eq 0 ]
  mapfile -d '' -t args < "${OSV_ARGS}"
  [ "${args[-1]}" = "${target}" ]
  [ "${args[-2]}" = "--lockfile=requirements.txt:${target}/${file}" ]
  [ "${args[-3]}" = --include-git-root ]
}

@test "OSV rejects nonexistent custom requirements" {
  prepare_osv_stub
  local target="${BATS_TEST_TMPDIR}/python"
  mkdir -p "${target}"
  run_osv_scan "${target}" "missing requirements.txt"
  [ "${status}" -eq 1 ]
  [ ! -f "${OSV_ARGS}" ]
}

@test "OSV defers a requirements override to a present uv.lock" {
  prepare_osv_stub
  local target="${BATS_TEST_TMPDIR}/python"
  mkdir -p "${target}"
  touch "${target}/uv.lock"
  run_osv_scan "${target}" "missing requirements.txt"
  [ "${status}" -eq 0 ]
  mapfile -d '' -t args < "${OSV_ARGS}"
  [ "${args[-1]}" = "${target}" ]
  [ "${args[-2]}" = --include-git-root ]
}

@test "OSV preserves vulnerability and execution failure exit codes" {
  prepare_osv_stub
  local target="${BATS_TEST_TMPDIR}/python"
  mkdir -p "${target}"
  run_osv_scan "${target}" "" OSV_EXIT_CODE=1
  [ "${status}" -eq 1 ]
  run_osv_scan "${target}" "" OSV_EXIT_CODE=2
  [ "${status}" -eq 2 ]
}

@test "OSV-Scanner scans container images and rejects invalid image references" {
  prepare_osv_stub
  # Stub docker and the OSV binary in one ordered log so the test can assert
  # the pull precedes the scan when no image artifact is supplied.
  export CALL_LOG="${BATS_TEST_TMPDIR}/call-log"
  mkdir -p "${BATS_TEST_TMPDIR}/docker-bin"
  cat > "${BATS_TEST_TMPDIR}/docker-bin/docker" << 'SH'
#!/usr/bin/env bash
printf 'docker %s\n' "$*" >> "${CALL_LOG}"
exit 0
SH
  chmod +x "${BATS_TEST_TMPDIR}/docker-bin/docker"
  cat > "${BATS_TEST_TMPDIR}/stub-bin/osv-scanner" << 'SH'
#!/usr/bin/env bash
printf '%s\0' "$@" > "${OSV_ARGS}"
printf 'scan %s\n' "$*" >> "${CALL_LOG}"
exit "${OSV_EXIT_CODE:-0}"
SH
  chmod +x "${BATS_TEST_TMPDIR}/stub-bin/osv-scanner"
  local ref='ghcr.io/example/app@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'
  : > "${CALL_LOG}"
  run_osv_scan "${ref}" "" SCAN_TYPE=image "PATH=${BATS_TEST_TMPDIR}/docker-bin:${PATH}" "IMAGE_ARTIFACT_NAME="
  [ "${status}" -eq 0 ]
  mapfile -d '' -t args < "${OSV_ARGS}"
  [ "${args[0]}" = scan ]
  [ "${args[1]}" = image ]
  [ "${args[2]}" = "${ref}" ]
  # No artifact supplied: the validated ref is pulled before scanning so a
  # stale local tag cannot be scanned when the registry tag has moved.
  grep -Fqx "docker pull ${ref}" "${CALL_LOG}"
  [ "$(head -n 1 "${CALL_LOG}")" = "docker pull ${ref}" ]
  # Artifact supplied (tarball already loaded): no pull.
  : > "${CALL_LOG}"
  run_osv_scan "${ref}" "" SCAN_TYPE=image "PATH=${BATS_TEST_TMPDIR}/docker-bin:${PATH}" "IMAGE_ARTIFACT_NAME=saved-image"
  [ "${status}" -eq 0 ]
  run ! grep -Fq "docker pull" "${CALL_LOG}"

  run_osv_scan "${ref}" "" SCAN_TYPE=image "PATH=${BATS_TEST_TMPDIR}/docker-bin:${PATH}" "IMAGE_ARTIFACT_NAME=" OSV_EXIT_CODE=128
  [ "${status}" -eq 128 ]

  rm -f "${OSV_ARGS}"
  run_osv_scan "--bad-flag" "" SCAN_TYPE=image "PATH=${BATS_TEST_TMPDIR}/docker-bin:${PATH}" "IMAGE_ARTIFACT_NAME="
  [ "${status}" -eq 1 ]
  [ ! -f "${OSV_ARGS}" ]

  run_osv_scan "ghcr.io/example/app with space" "" SCAN_TYPE=image "PATH=${BATS_TEST_TMPDIR}/docker-bin:${PATH}" "IMAGE_ARTIFACT_NAME="
  [ "${status}" -eq 1 ]
  [ ! -f "${OSV_ARGS}" ]
}

@test "OWASP dep-scan saves and scans container images in read-only mode" {
  local scan_script="${BATS_TEST_TMPDIR}/owasp-scan.sh"
  yq -r '.jobs."owasp-dep-scan".steps[] | select(.id == "scan") | .run' "${OWASP_WORKFLOW}" > "${scan_script}"
  local depscan_image
  depscan_image="$(yq -r '.jobs."owasp-dep-scan".env.DEPSCAN_IMAGE' "${OWASP_WORKFLOW}")"

  mkdir -p "${BATS_TEST_TMPDIR}/docker-bin" "${BATS_TEST_TMPDIR}/runner-temp"
  export DOCKER_LOG="${BATS_TEST_TMPDIR}/docker-log"
  cat > "${BATS_TEST_TMPDIR}/docker-bin/docker" << 'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${DOCKER_LOG}"
case "$1" in
  image)
    # docker image inspect <ref>: DOCKER_INSPECT_EXIT_CODE defaults to success.
    exit "${DOCKER_INSPECT_EXIT_CODE:-0}"
    ;;
  pull) exit 0 ;;
  save)
    shift
    while (( $# )); do
      if [[ "$1" == -o ]]; then
        printf 'tar' > "$2"
        exit 0
      fi
      shift
    done
    exit 1
    ;;
  run)
    printf '{}' > "${RUNNER_TEMP}/dep-scan-reports/report.json"
    exit 0
    ;;
  *) exit 1 ;;
esac
SH
  chmod +x "${BATS_TEST_TMPDIR}/docker-bin/docker"

  local ref='ghcr.io/example/app:1.0.0'
  : > "${DOCKER_LOG}"
  run env "PATH=${BATS_TEST_TMPDIR}/docker-bin:${PATH}" \
    "RUNNER_TEMP=${BATS_TEST_TMPDIR}/runner-temp" \
    "DEPSCAN_IMAGE=${depscan_image}" \
    "SCAN_TYPE=image" \
    "PACKAGE_PATH=${ref}" \
    "IMAGE_ARTIFACT_NAME=" \
    bash -euo pipefail "${scan_script}"
  [ "${status}" -eq 0 ]
  grep -Fqx "pull ${ref}" "${DOCKER_LOG}"
  grep -Fq "save -o ${BATS_TEST_TMPDIR}/runner-temp/image.tar ${ref}" "${DOCKER_LOG}"
  grep -Fq -- '--read-only' "${DOCKER_LOG}"
  grep -Fq -- '--cap-drop ALL' "${DOCKER_LOG}"
  grep -Fq -- '--security-opt no-new-privileges' "${DOCKER_LOG}"
  grep -Fq "source=${BATS_TEST_TMPDIR}/runner-temp/image.tar,target=/input/image.tar,readonly" "${DOCKER_LOG}"
  grep -Fq -- '--src /input/image.tar --type docker' "${DOCKER_LOG}"

  : > "${DOCKER_LOG}"
  run env "PATH=${BATS_TEST_TMPDIR}/docker-bin:${PATH}" \
    "RUNNER_TEMP=${BATS_TEST_TMPDIR}/runner-temp" \
    "DEPSCAN_IMAGE=${depscan_image}" \
    "SCAN_TYPE=image" \
    "PACKAGE_PATH=${ref}" \
    "IMAGE_ARTIFACT_NAME=saved-image" \
    bash -euo pipefail "${scan_script}"
  [ "${status}" -eq 0 ]
  run ! grep -Fq "pull ${ref}" "${DOCKER_LOG}"
  grep -Fq "save -o ${BATS_TEST_TMPDIR}/runner-temp/image.tar ${ref}" "${DOCKER_LOG}"

  # The ref may not resolve locally (e.g. a digest ref loaded from a tarball
  # saved by tag); pull when inspect misses instead of failing at save.
  : > "${DOCKER_LOG}"
  run env "PATH=${BATS_TEST_TMPDIR}/docker-bin:${PATH}" \
    "RUNNER_TEMP=${BATS_TEST_TMPDIR}/runner-temp" \
    "DEPSCAN_IMAGE=${depscan_image}" \
    "SCAN_TYPE=image" \
    "PACKAGE_PATH=${ref}" \
    "IMAGE_ARTIFACT_NAME=saved-image" \
    "DOCKER_INSPECT_EXIT_CODE=1" \
    bash -euo pipefail "${scan_script}"
  [ "${status}" -eq 0 ]
  grep -Fqx "pull ${ref}" "${DOCKER_LOG}"
  grep -Fq "save -o ${BATS_TEST_TMPDIR}/runner-temp/image.tar ${ref}" "${DOCKER_LOG}"

  run env "PATH=${BATS_TEST_TMPDIR}/docker-bin:${PATH}" \
    "RUNNER_TEMP=${BATS_TEST_TMPDIR}/runner-temp" \
    "DEPSCAN_IMAGE=${depscan_image}" \
    "SCAN_TYPE=image" \
    "PACKAGE_PATH=--bad-ref" \
    "IMAGE_ARTIFACT_NAME=" \
    bash -euo pipefail "${scan_script}"
  [ "${status}" -eq 1 ]
}
