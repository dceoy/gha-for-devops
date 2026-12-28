#!/usr/bin/env bats

bats_require_minimum_version 1.5.0

setup() {
  REPO_ROOT="$(git -C "${BATS_TEST_DIRNAME}" rev-parse --show-toplevel)"
  WORKFLOW="${REPO_ROOT}/.github/workflows/dependabot-auto-merge.yml"
  PROVENANCE_SCRIPT="${BATS_TEST_TMPDIR}/provenance.sh"
  APPROVE_SCRIPT="${BATS_TEST_TMPDIR}/approve.sh"
  MERGE_STATE_SCRIPT="${BATS_TEST_TMPDIR}/merge-state.sh"
  REQUIRED_CHECKS_SCRIPT="${BATS_TEST_TMPDIR}/required-checks.sh"
  MERGE_SCRIPT="${BATS_TEST_TMPDIR}/merge.sh"
  extract_step "provenance" "${PROVENANCE_SCRIPT}"
  extract_step "approve-pr" "${APPROVE_SCRIPT}"
  extract_step "merge-state" "${MERGE_STATE_SCRIPT}"
  extract_step "required-checks" "${REQUIRED_CHECKS_SCRIPT}"
  extract_step "merge-pr" "${MERGE_SCRIPT}"

  export MOCK_BIN="${BATS_TEST_TMPDIR}/bin"
  export GH_LOG="${BATS_TEST_TMPDIR}/gh.log"
  export GITHUB_OUTPUT="${BATS_TEST_TMPDIR}/github-output"
  export MOCK_PR_FILE="${BATS_TEST_TMPDIR}/pr.json"
  export MOCK_COMMITS_FILE="${BATS_TEST_TMPDIR}/commits.json"
  EXPECTED_HEAD_SHA="1111111111111111111111111111111111111111"
  mkdir -p "${MOCK_BIN}"
  : > "${GH_LOG}"
  : > "${GITHUB_OUTPUT}"

  write_mock_gh
}

extract_step() {
  local step_id="$1"
  local output_script="$2"

  yq -r ".jobs.\"dependabot-auto-merge\".steps[] | select(.id == \"${step_id}\") | .run" \
    "${WORKFLOW}" > "${output_script}"
}

write_mock_gh() {
  cat > "${MOCK_BIN}/gh" << 'EOF'
#!/usr/bin/env bash
set -euo pipefail

printf '%s\n' "$*" >> "${GH_LOG}"

if [[ "${1:-}" == "api" ]]; then
  shift
  method="GET"
  jq_filter=""
  endpoint=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --method | -X)
        method="$2"
        shift 2
        ;;
      --jq | -q)
        jq_filter="$2"
        shift 2
        ;;
      --paginate | --slurp)
        shift
        ;;
      -f | -F | -H)
        shift 2
        ;;
      *)
        endpoint="$1"
        shift
        ;;
    esac
  done

  if [[ "${method}" == "POST" && "${endpoint}" == */pulls/*/reviews ]]; then
    if [[ -n "${MOCK_REVIEW_FAIL:-}" ]]; then
      printf '%s\n' "${MOCK_REVIEW_FAIL}" >&2
      exit 1
    fi
    printf '{"id":1,"state":"APPROVED"}\n'
    exit 0
  fi

  if [[ "${endpoint}" == */pulls/*/commits* ]]; then
    if [[ -n "${MOCK_COMMITS_FAIL:-}" ]]; then
      printf '%s\n' "${MOCK_COMMITS_FAIL}" >&2
      exit 1
    fi
    cat "${MOCK_COMMITS_FILE}"
    exit 0
  fi

  if [[ "${endpoint}" == */pulls/* ]]; then
    if [[ -n "${MOCK_PR_FAIL:-}" ]]; then
      printf '%s\n' "${MOCK_PR_FAIL}" >&2
      exit 1
    fi
    body="$(cat "${MOCK_PR_FILE}")"
    if [[ -n "${jq_filter}" ]]; then
      printf '%s\n' "${body}" | jq -r "${jq_filter}"
    else
      printf '%s\n' "${body}"
    fi
    exit 0
  fi

  printf 'Unexpected gh api call: %s\n' "${endpoint}" >&2
  exit 1
fi

if [[ "${1:-}" == "pr" && "${2:-}" == "merge" ]]; then
  if [[ "$*" == *"--disable-auto"* ]]; then
    if [[ -n "${MOCK_DISABLE_AUTO_STDERR:-}" ]]; then
      printf '%s\n' "${MOCK_DISABLE_AUTO_STDERR}" >&2
    fi
    exit "${MOCK_DISABLE_AUTO_EXIT:-0}"
  fi
  if [[ -n "${MOCK_MERGE_FAIL:-}" ]]; then
    printf '%s\n' "${MOCK_MERGE_FAIL}" >&2
    exit 1
  fi
  exit 0
fi

if [[ "${1:-}" == "pr" && "${2:-}" == "view" ]]; then
  printf '%s\n' "${MOCK_MERGE_STATE:-CLEAN}"
  exit 0
fi

if [[ "${1:-}" == "pr" && "${2:-}" == "checks" ]]; then
  if [[ -n "${MOCK_CHECKS_OUTPUT:-}" ]]; then
    printf '%s\n' "${MOCK_CHECKS_OUTPUT}"
  fi
  exit "${MOCK_CHECKS_EXIT:-0}"
fi

printf 'Unexpected gh invocation: %s\n' "$*" >&2
exit 1
EOF
  chmod +x "${MOCK_BIN}/gh"
}

commit_json() {
  local sha="$1"
  local author_json="$2"
  local committer_json="$3"
  local verified="$4"
  local default_parents='[{"sha":"0000000000000000000000000000000000000000"}]'
  local parents_json="${5:-${default_parents}}"
  local email="${6:-49699333+dependabot[bot]@users.noreply.github.com}"

  jq -cn \
    --arg sha "${sha}" \
    --argjson author "${author_json}" \
    --argjson committer "${committer_json}" \
    --argjson verified "${verified}" \
    --argjson parents "${parents_json}" \
    --arg email "${email}" \
    '{
      sha: $sha,
      author: $author,
      committer: $committer,
      commit: {
        author: { name: "dependabot[bot]", email: $email },
        committer: { name: "GitHub", email: "noreply@github.com" },
        verification: { verified: $verified }
      },
      parents: $parents
    }'
}

dependabot_commit() {
  local sha="$1"
  local committer="${2:-web-flow}"
  local verified="${3:-true}"
  local default_parents='[{"sha":"0000000000000000000000000000000000000000"}]'
  local parents_json="${4:-${default_parents}}"

  commit_json \
    "${sha}" \
    '{"login":"dependabot[bot]"}' \
    "{\"login\":\"${committer}\"}" \
    "${verified}" \
    "${parents_json}"
}

# Write the live PR fixture and treat its head as the one that triggered the run.
# Tests of a stale run override EXPECTED_HEAD_SHA afterwards.
write_pr_fixture() {
  local head_sha="$1"
  local commits="$2"

  EXPECTED_HEAD_SHA="${head_sha}"
  jq -cn --arg sha "${head_sha}" --argjson commits "${commits}" \
    '{ head: { sha: $sha }, commits: $commits }' > "${BATS_TEST_TMPDIR}/pr.json"
}

run_provenance() {
  : > "${GITHUB_OUTPUT}"
  run env \
    PATH="${MOCK_BIN}:${PATH}" \
    GITHUB_REPOSITORY="octo-org/example" \
    PR_NUMBER="42" \
    PR_URL="https://github.com/octo-org/example/pull/42" \
    EXPECTED_HEAD_SHA="${EXPECTED_HEAD_SHA}" \
    GITHUB_OUTPUT="${GITHUB_OUTPUT}" \
    GH_LOG="${GH_LOG}" \
    MOCK_PR_FILE="${MOCK_PR_FILE:-}" \
    MOCK_COMMITS_FILE="${MOCK_COMMITS_FILE:-}" \
    MOCK_PR_FAIL="${MOCK_PR_FAIL:-}" \
    MOCK_COMMITS_FAIL="${MOCK_COMMITS_FAIL:-}" \
    MOCK_DISABLE_AUTO_EXIT="${MOCK_DISABLE_AUTO_EXIT:-0}" \
    MOCK_DISABLE_AUTO_STDERR="${MOCK_DISABLE_AUTO_STDERR:-}" \
    bash -euo pipefail "${PROVENANCE_SCRIPT}"
}

run_approve() {
  local sha="$1"

  run env \
    PATH="${MOCK_BIN}:${PATH}" \
    GITHUB_REPOSITORY="octo-org/example" \
    PR_NUMBER="42" \
    PR_URL="https://github.com/octo-org/example/pull/42" \
    INSPECTED_HEAD_SHA="${sha}" \
    GH_LOG="${GH_LOG}" \
    MOCK_PR_FILE="${MOCK_PR_FILE:-}" \
    MOCK_PR_FAIL="${MOCK_PR_FAIL:-}" \
    MOCK_REVIEW_FAIL="${MOCK_REVIEW_FAIL:-}" \
    bash -euo pipefail "${APPROVE_SCRIPT}"
}

run_merge() {
  local sha="$1"

  run env \
    PATH="${MOCK_BIN}:${PATH}" \
    GITHUB_REPOSITORY="octo-org/example" \
    PR_NUMBER="42" \
    PR_URL="https://github.com/octo-org/example/pull/42" \
    INSPECTED_HEAD_SHA="${sha}" \
    GH_LOG="${GH_LOG}" \
    MOCK_PR_FILE="${MOCK_PR_FILE:-}" \
    MOCK_PR_FAIL="${MOCK_PR_FAIL:-}" \
    MOCK_MERGE_FAIL="${MOCK_MERGE_FAIL:-}" \
    bash -euo pipefail "${MERGE_SCRIPT}"
}

@test "provenance step runs first, gates metadata and approval independent of unconditional, and has no bypass input" {
  [ "$(yq -r '.jobs."dependabot-auto-merge".steps[0].id' "${WORKFLOW}")" = "provenance" ]
  [ "$(yq -r '.jobs."dependabot-auto-merge".steps[] | select(.id == "metadata") | .if' "${WORKFLOW}")" = "steps.provenance.outputs.pure == 'true'" ]
  [ "$(yq -r '.jobs."dependabot-auto-merge".steps[] | select(.id == "safe-update") | .if' "${WORKFLOW}")" = "steps.provenance.outputs.pure == 'true'" ]
  [ "$(yq -r '.jobs."dependabot-auto-merge".steps[] | select(.id == "approve-pr") | .if' "${WORKFLOW}")" = "steps.provenance.outputs.pure == 'true' && (inputs.unconditional || steps.safe-update.outputs.safe == 'true')" ]
  [ "$(yq -r '.on.workflow_call.inputs | keys | sort | join(",")' "${WORKFLOW}")" = "auto-merge-after-requirements,runs-on,unconditional" ]

  local merge_run
  merge_run="$(cat "${MERGE_SCRIPT}")"
  [[ "${merge_run}" == *"--match-head-commit"* ]]
  [[ "${merge_run}" != *"--auto"* ]]
}

@test "pure verified Dependabot commit (web-flow) passes provenance, approves bound SHA, and merges directly" {
  local sha="1111111111111111111111111111111111111111"
  write_pr_fixture "${sha}" 1
  printf '[[%s]]\n' "$(dependabot_commit "${sha}" "web-flow" true)" > "${BATS_TEST_TMPDIR}/commits.json"

  run_provenance
  [ "${status}" -eq 0 ]
  grep -Fxq "pure=true" "${GITHUB_OUTPUT}"
  grep -Fxq "head_sha=${sha}" "${GITHUB_OUTPUT}"
  run ! grep -Fq -- "--disable-auto" "${GH_LOG}"

  run_approve "${sha}"
  [ "${status}" -eq 0 ]
  grep -Fq "api --method POST repos/octo-org/example/pulls/42/reviews -f event=APPROVE -f commit_id=${sha}" "${GH_LOG}"

  run_merge "${sha}"
  [ "${status}" -eq 0 ]
  grep -Fq "pr merge --merge --delete-branch --match-head-commit ${sha} https://github.com/octo-org/example/pull/42" "${GH_LOG}"
}

@test "pure verified Dependabot commit with dependabot[bot] committer passes provenance" {
  local sha="2222222222222222222222222222222222222222"
  write_pr_fixture "${sha}" 1
  printf '[[%s]]\n' "$(dependabot_commit "${sha}" "dependabot[bot]" true)" > "${BATS_TEST_TMPDIR}/commits.json"

  run_provenance
  [ "${status}" -eq 0 ]
  grep -Fxq "pure=true" "${GITHUB_OUTPUT}"
  grep -Fxq "head_sha=${sha}" "${GITHUB_OUTPUT}"
}

@test "Muse agent commit is rejected as mixed history, disables auto-merge, and succeeds with notice" {
  local bot_sha="1111111111111111111111111111111111111111"
  local muse_sha="3333333333333333333333333333333333333333"
  write_pr_fixture "${muse_sha}" 2
  printf '[[%s,%s]]\n' \
    "$(dependabot_commit "${bot_sha}")" \
    "$(commit_json "${muse_sha}" '{"login":"muse-dev[bot]"}' '{"login":"web-flow"}' true)" \
    > "${BATS_TEST_TMPDIR}/commits.json"

  run_provenance
  [ "${status}" -eq 0 ]
  grep -Fxq "pure=false" "${GITHUB_OUTPUT}"
  grep -Fq "pr merge --disable-auto https://github.com/octo-org/example/pull/42" "${GH_LOG}"
  [[ "${output}" == *"::notice::"* ]]
  [[ "${output}" == *"${muse_sha}"* ]]
}

@test "owner commit is rejected as mixed history with offending SHA notice" {
  local bot_sha="1111111111111111111111111111111111111111"
  local owner_sha="4444444444444444444444444444444444444444"
  write_pr_fixture "${owner_sha}" 2
  printf '[[%s,%s]]\n' \
    "$(dependabot_commit "${bot_sha}")" \
    "$(commit_json "${owner_sha}" '{"login":"dceoy"}' '{"login":"web-flow"}' true)" \
    > "${BATS_TEST_TMPDIR}/commits.json"

  run_provenance
  [ "${status}" -eq 0 ]
  grep -Fxq "pure=false" "${GITHUB_OUTPUT}"
  grep -Fq "pr merge --disable-auto" "${GH_LOG}"
  [[ "${output}" == *"::notice::"* ]]
  [[ "${output}" == *"${owner_sha}"* ]]
}

@test "unsigned Dependabot commit is rejected" {
  local unsigned_sha="5555555555555555555555555555555555555555"
  write_pr_fixture "${unsigned_sha}" 1
  printf '[[%s]]\n' "$(dependabot_commit "${unsigned_sha}" "web-flow" false)" > "${BATS_TEST_TMPDIR}/commits.json"

  run_provenance
  [ "${status}" -eq 0 ]
  grep -Fxq "pure=false" "${GITHUB_OUTPUT}"
  grep -Fq "pr merge --disable-auto" "${GH_LOG}"
  [[ "${output}" == *"::notice::"* ]]
  [[ "${output}" == *"${unsigned_sha}"* ]]
}

@test "spoofed Dependabot email with non-Dependabot login is rejected with no email exception" {
  local spoof_sha="6666666666666666666666666666666666666666"
  write_pr_fixture "${spoof_sha}" 1
  printf '[[%s]]\n' \
    "$(commit_json "${spoof_sha}" '{"login":"attacker"}' '{"login":"web-flow"}' true '[{"sha":"0000000000000000000000000000000000000000"}]' '49699333+dependabot[bot]@users.noreply.github.com')" \
    > "${BATS_TEST_TMPDIR}/commits.json"

  run_provenance
  [ "${status}" -eq 0 ]
  grep -Fxq "pure=false" "${GITHUB_OUTPUT}"
  grep -Fq "pr merge --disable-auto" "${GH_LOG}"
  [[ "${output}" == *"${spoof_sha}"* ]]
}

@test "null author or committer identities are rejected" {
  local null_author_sha="7777777777777777777777777777777777777777"
  write_pr_fixture "${null_author_sha}" 1
  printf '[[%s]]\n' \
    "$(commit_json "${null_author_sha}" 'null' '{"login":"web-flow"}' true)" \
    > "${BATS_TEST_TMPDIR}/commits.json"

  run_provenance
  [ "${status}" -eq 0 ]
  grep -Fxq "pure=false" "${GITHUB_OUTPUT}"
  [[ "${output}" == *"${null_author_sha}"* ]]

  local null_committer_sha="8888888888888888888888888888888888888888"
  write_pr_fixture "${null_committer_sha}" 1
  printf '[[%s]]\n' \
    "$(commit_json "${null_committer_sha}" '{"login":"dependabot[bot]"}' 'null' true)" \
    > "${BATS_TEST_TMPDIR}/commits.json"

  run_provenance
  [ "${status}" -eq 0 ]
  grep -Fxq "pure=false" "${GITHUB_OUTPUT}"
  [[ "${output}" == *"${null_committer_sha}"* ]]
}

@test "human-then-bot history is rejected even when head commit is Dependabot" {
  local human_sha="9999999999999999999999999999999999999999"
  local bot_head_sha="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
  write_pr_fixture "${bot_head_sha}" 2
  printf '[[%s,%s]]\n' \
    "$(commit_json "${human_sha}" '{"login":"dceoy"}' '{"login":"web-flow"}' true)" \
    "$(dependabot_commit "${bot_head_sha}")" \
    > "${BATS_TEST_TMPDIR}/commits.json"

  run_provenance
  [ "${status}" -eq 0 ]
  grep -Fxq "pure=false" "${GITHUB_OUTPUT}"
  grep -Fq "pr merge --disable-auto" "${GH_LOG}"
  [[ "${output}" == *"${human_sha}"* ]]
}

@test "base merge commit is rejected even if verified" {
  local bot_sha="1111111111111111111111111111111111111111"
  local merge_sha="bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
  local two_parents='[{"sha":"1111111111111111111111111111111111111111"},{"sha":"cccccccccccccccccccccccccccccccccccccccc"}]'
  write_pr_fixture "${merge_sha}" 2
  printf '[[%s,%s]]\n' \
    "$(dependabot_commit "${bot_sha}")" \
    "$(dependabot_commit "${merge_sha}" "web-flow" true "${two_parents}")" \
    > "${BATS_TEST_TMPDIR}/commits.json"

  run_provenance
  [ "${status}" -eq 0 ]
  grep -Fxq "pure=false" "${GITHUB_OUTPUT}"
  grep -Fq "pr merge --disable-auto" "${GH_LOG}"
  [[ "${output}" == *"${merge_sha}"* ]]
}

@test "clean recreate after mixed history restores auto-merge eligibility" {
  local mixed_sha="dddddddddddddddddddddddddddddddddddddddd"
  local recreated_sha="eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"

  write_pr_fixture "${mixed_sha}" 2
  printf '[[%s,%s]]\n' \
    "$(dependabot_commit "1111111111111111111111111111111111111111")" \
    "$(commit_json "${mixed_sha}" '{"login":"dceoy"}' '{"login":"web-flow"}' true)" \
    > "${BATS_TEST_TMPDIR}/commits.json"

  run_provenance
  [ "${status}" -eq 0 ]
  grep -Fxq "pure=false" "${GITHUB_OUTPUT}"

  : > "${GH_LOG}"
  write_pr_fixture "${recreated_sha}" 1
  printf '[[%s]]\n' "$(dependabot_commit "${recreated_sha}")" > "${BATS_TEST_TMPDIR}/commits.json"

  run_provenance
  [ "${status}" -eq 0 ]
  grep -Fxq "pure=true" "${GITHUB_OUTPUT}"
  grep -Fxq "head_sha=${recreated_sha}" "${GITHUB_OUTPUT}"
  run ! grep -Fq -- "--disable-auto" "${GH_LOG}"
}

@test "pagination inspects all pages via --paginate --slurp per_page=100" {
  local head_sha="f000000000000000000000000000000000000102"
  local page1
  local page2
  page1="$(jq -cn '[range(1; 101) | {
    sha: ("f" + (tostring | ("000000000000000000000000000000000000000" + .) | .[-39:])),
    author: { login: "dependabot[bot]" },
    committer: { login: "web-flow" },
    commit: { verification: { verified: true } },
    parents: [{ sha: "0000000000000000000000000000000000000000" }]
  }]')"
  page2="$(jq -cn --arg head "${head_sha}" '[
    {
      sha: "f000000000000000000000000000000000000101",
      author: { login: "dependabot[bot]" },
      committer: { login: "web-flow" },
      commit: { verification: { verified: true } },
      parents: [{ sha: "0000000000000000000000000000000000000000" }]
    },
    {
      sha: $head,
      author: { login: "dependabot[bot]" },
      committer: { login: "web-flow" },
      commit: { verification: { verified: true } },
      parents: [{ sha: "0000000000000000000000000000000000000000" }]
    }
  ]')"
  write_pr_fixture "${head_sha}" 102
  printf '[%s,%s]\n' "${page1}" "${page2}" > "${BATS_TEST_TMPDIR}/commits.json"

  run_provenance
  [ "${status}" -eq 0 ]
  grep -Fxq "pure=true" "${GITHUB_OUTPUT}"
  grep -Fq "api --paginate --slurp repos/octo-org/example/pulls/42/commits?per_page=100" "${GH_LOG}"

  local offending_page2
  local bad_sha="f000000000000000000000000000000000000101"
  offending_page2="$(jq -cn --arg bad "${bad_sha}" --arg head "${head_sha}" '[
    {
      sha: $bad,
      author: { login: "dceoy" },
      committer: { login: "web-flow" },
      commit: { verification: { verified: true } },
      parents: [{ sha: "0000000000000000000000000000000000000000" }]
    },
    {
      sha: $head,
      author: { login: "dependabot[bot]" },
      committer: { login: "web-flow" },
      commit: { verification: { verified: true } },
      parents: [{ sha: "0000000000000000000000000000000000000000" }]
    }
  ]')"
  printf '[%s,%s]\n' "${page1}" "${offending_page2}" > "${BATS_TEST_TMPDIR}/commits.json"

  run_provenance
  [ "${status}" -eq 0 ]
  grep -Fxq "pure=false" "${GITHUB_OUTPUT}"
  [[ "${output}" == *"${bad_sha}"* ]]
}

@test "truncation, count mismatch, >250 commits, and malformed/empty lists fail closed and attempt auto-merge cancellation" {
  local sha="1111111111111111111111111111111111111111"

  # Count mismatch / truncated list
  write_pr_fixture "${sha}" 3
  printf '[[%s]]\n' "$(dependabot_commit "${sha}")" > "${BATS_TEST_TMPDIR}/commits.json"
  run_provenance
  [ "${status}" -ne 0 ]
  grep -Fq "pr merge --disable-auto" "${GH_LOG}"
  [[ "${output}" == *"Commit count mismatch"* ]]

  # Over 250-commit REST API limit
  : > "${GH_LOG}"
  write_pr_fixture "${sha}" 251
  run_provenance
  [ "${status}" -ne 0 ]
  grep -Fq "pr merge --disable-auto" "${GH_LOG}"
  [[ "${output}" == *"250-commit"* ]]

  # Empty commit list
  : > "${GH_LOG}"
  write_pr_fixture "${sha}" 1
  printf '[[]]\n' > "${BATS_TEST_TMPDIR}/commits.json"
  run_provenance
  [ "${status}" -ne 0 ]
  grep -Fq "pr merge --disable-auto" "${GH_LOG}"

  # Malformed commit response
  : > "${GH_LOG}"
  printf '{"message":"unexpected"}\n' > "${BATS_TEST_TMPDIR}/commits.json"
  run_provenance
  [ "${status}" -ne 0 ]
  grep -Fq "pr merge --disable-auto" "${GH_LOG}"
}

@test "duplicate commit SHA with expected count fails closed" {
  local head_sha="1212121212121212121212121212121212121212"
  write_pr_fixture "${head_sha}" 2
  printf '[[%s,%s]]\n' \
    "$(dependabot_commit "${head_sha}")" \
    "$(dependabot_commit "${head_sha}")" \
    > "${BATS_TEST_TMPDIR}/commits.json"

  run_provenance
  [ "${status}" -ne 0 ]
  grep -Fq "pr merge --disable-auto" "${GH_LOG}"
  [[ "${output}" == *"Duplicate commit SHA"* ]]
  [[ "${output}" == *"${head_sha}"* ]]
}

@test "omitted, null, or false parents and missing verification fail closed" {
  local sha="1313131313131313131313131313131313131313"
  local base_commit
  base_commit="$(dependabot_commit "${sha}")"
  write_pr_fixture "${sha}" 1

  printf '[[%s]]\n' "$(jq -c 'del(.parents)' <<< "${base_commit}")" > "${BATS_TEST_TMPDIR}/commits.json"
  run_provenance
  [ "${status}" -ne 0 ]
  grep -Fq "pr merge --disable-auto" "${GH_LOG}"
  [[ "${output}" == *"Malformed commit provenance"* ]]
  [[ "${output}" == *"${sha}"* ]]

  : > "${GH_LOG}"
  printf '[[%s]]\n' "$(jq -c '.parents = null' <<< "${base_commit}")" > "${BATS_TEST_TMPDIR}/commits.json"
  run_provenance
  [ "${status}" -ne 0 ]
  grep -Fq "pr merge --disable-auto" "${GH_LOG}"
  [[ "${output}" == *"Malformed commit provenance"* ]]

  : > "${GH_LOG}"
  printf '[[%s]]\n' "$(jq -c '.parents = false' <<< "${base_commit}")" > "${BATS_TEST_TMPDIR}/commits.json"
  run_provenance
  [ "${status}" -ne 0 ]
  grep -Fq "pr merge --disable-auto" "${GH_LOG}"
  [[ "${output}" == *"Malformed commit provenance"* ]]

  : > "${GH_LOG}"
  printf '[[%s]]\n' "$(jq -c 'del(.commit.verification)' <<< "${base_commit}")" > "${BATS_TEST_TMPDIR}/commits.json"
  run_provenance
  [ "${status}" -ne 0 ]
  grep -Fq "pr merge --disable-auto" "${GH_LOG}"
  [[ "${output}" == *"Malformed commit provenance"* ]]

  : > "${GH_LOG}"
  printf '[[%s]]\n' "$(jq -c '.commit = "x"' <<< "${base_commit}")" > "${BATS_TEST_TMPDIR}/commits.json"
  run_provenance
  [ "${status}" -ne 0 ]
  grep -Fq "pr merge --disable-auto" "${GH_LOG}"
  [[ "${output}" == *"Malformed commit provenance"* ]]
}

@test "API errors fail closed and attempt auto-merge cancellation" {
  MOCK_PR_FAIL="HTTP 502 Bad Gateway" run_provenance
  [ "${status}" -ne 0 ]
  grep -Fq "pr merge --disable-auto" "${GH_LOG}"

  : > "${GH_LOG}"
  local sha="1111111111111111111111111111111111111111"
  write_pr_fixture "${sha}" 1
  MOCK_COMMITS_FAIL="HTTP 503 Service Unavailable" run_provenance
  [ "${status}" -ne 0 ]
  grep -Fq "pr merge --disable-auto" "${GH_LOG}"
}

@test "auto-merge cancellation handles already-disabled state and fails closed on cancellation failure" {
  local owner_sha="4444444444444444444444444444444444444444"
  write_pr_fixture "${owner_sha}" 1
  printf '[[%s]]\n' \
    "$(commit_json "${owner_sha}" '{"login":"dceoy"}' '{"login":"web-flow"}' true)" \
    > "${BATS_TEST_TMPDIR}/commits.json"

  MOCK_DISABLE_AUTO_EXIT=1 \
    MOCK_DISABLE_AUTO_STDERR="GraphQL: Pull request is not in auto-merge state" \
    run_provenance
  [ "${status}" -eq 0 ]
  grep -Fxq "pure=false" "${GITHUB_OUTPUT}"
  [[ "${output}" == *"${owner_sha}"* ]]

  MOCK_DISABLE_AUTO_EXIT=1 \
    MOCK_DISABLE_AUTO_STDERR="GraphQL: HTTP 500 internal error" \
    run_provenance
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"Failed to disable auto-merge"* ]]
}

@test "expected head SHA is bound to the triggering pull request event" {
  [ "$(yq -r '.jobs."dependabot-auto-merge".env.EXPECTED_HEAD_SHA' "${WORKFLOW}")" = "\${{ github.event.pull_request.head.sha }}" ]
}

@test "stale run whose live head is newer than the event head fails closed without approve or merge" {
  local event_sha="1111111111111111111111111111111111111111"
  local newer_sha="9999999999999999999999999999999999999999"
  write_pr_fixture "${newer_sha}" 1
  printf '[[%s]]\n' "$(dependabot_commit "${newer_sha}")" > "${BATS_TEST_TMPDIR}/commits.json"
  EXPECTED_HEAD_SHA="${event_sha}"

  run_provenance
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"${event_sha}"*"${newer_sha}"*"aborting stale run"* ]]
  [ ! -s "${GITHUB_OUTPUT}" ]
  grep -Fxq "pr merge --disable-auto https://github.com/octo-org/example/pull/42" "${GH_LOG}"
  run ! grep -Fq "/reviews" "${GH_LOG}"
  run ! grep -Fq -- "--match-head-commit" "${GH_LOG}"
}

@test "missing or malformed expected head SHA fails closed before reading the pull request" {
  local invalid_sha
  write_pr_fixture "1111111111111111111111111111111111111111" 1

  for invalid_sha in "" "main" "1111111"; do
    : > "${GH_LOG}"
    EXPECTED_HEAD_SHA="${invalid_sha}"
    run_provenance
    [ "${status}" -ne 0 ]
    [[ "${output}" == *"Missing or invalid expected head SHA"* ]]
    [ ! -s "${GITHUB_OUTPUT}" ]
    [ "$(cat "${GH_LOG}")" = "pr merge --disable-auto https://github.com/octo-org/example/pull/42" ]
  done
}

@test "head change between inspection and merge aborts against the event head" {
  local event_sha="1111111111111111111111111111111111111111"
  local newer_sha="9999999999999999999999999999999999999999"
  local inspected_sha
  write_pr_fixture "${event_sha}" 1
  printf '[[%s]]\n' "$(dependabot_commit "${event_sha}")" > "${BATS_TEST_TMPDIR}/commits.json"

  run_provenance
  [ "${status}" -eq 0 ]
  inspected_sha="$(sed -n 's/^head_sha=//p' "${GITHUB_OUTPUT}")"
  [ "${inspected_sha}" = "${event_sha}" ]
  run_approve "${inspected_sha}"
  [ "${status}" -eq 0 ]

  write_pr_fixture "${newer_sha}" 1
  run_merge "${inspected_sha}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"aborting stale run"* ]]
  run ! grep -Fq "pr merge" "${GH_LOG}"
}

@test "stale head SHA aborts before approve and before merge without calling review or merge" {
  local inspected_sha="1111111111111111111111111111111111111111"
  local moved_sha="9999999999999999999999999999999999999999"
  write_pr_fixture "${moved_sha}" 2

  run_approve "${inspected_sha}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"aborting stale run"* ]]
  run ! grep -Fq "/reviews" "${GH_LOG}"

  : > "${GH_LOG}"
  run_merge "${inspected_sha}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"aborting stale run"* ]]
  run ! grep -Fq "pr merge" "${GH_LOG}"
}

@test "UNSTABLE mergeStateStatus with no required checks proceeds to direct SHA-guarded merge" {
  local sha="1111111111111111111111111111111111111111"
  write_pr_fixture "${sha}" 1

  : > "${GITHUB_OUTPUT}"
  run env \
    PATH="${MOCK_BIN}:${PATH}" \
    PR_URL="https://github.com/octo-org/example/pull/42" \
    GITHUB_OUTPUT="${GITHUB_OUTPUT}" \
    GH_LOG="${GH_LOG}" \
    MOCK_MERGE_STATE="UNSTABLE" \
    bash -euo pipefail "${MERGE_STATE_SCRIPT}"
  [ "${status}" -eq 0 ]
  grep -Fxq "status=UNSTABLE" "${GITHUB_OUTPUT}"

  run env \
    PATH="${MOCK_BIN}:${PATH}" \
    PR_URL="https://github.com/octo-org/example/pull/42" \
    GH_LOG="${GH_LOG}" \
    MOCK_CHECKS_EXIT=1 \
    MOCK_CHECKS_OUTPUT="no required checks reported on the 'dependabot/npm/foo' branch" \
    bash -euo pipefail "${REQUIRED_CHECKS_SCRIPT}"
  [ "${status}" -eq 0 ]

  run_merge "${sha}"
  [ "${status}" -eq 0 ]
  grep -Fq "pr merge --merge --delete-branch --match-head-commit ${sha} https://github.com/octo-org/example/pull/42" "${GH_LOG}"

  run env \
    PATH="${MOCK_BIN}:${PATH}" \
    PR_URL="https://github.com/octo-org/example/pull/42" \
    GH_LOG="${GH_LOG}" \
    MOCK_CHECKS_EXIT=1 \
    MOCK_CHECKS_OUTPUT="ci / test fail 12s https://github.com/octo-org/example/actions/runs/1" \
    bash -euo pipefail "${REQUIRED_CHECKS_SCRIPT}"
  [ "${status}" -ne 0 ]
}
