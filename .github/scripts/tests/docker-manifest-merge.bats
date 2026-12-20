#!/usr/bin/env bats

bats_require_minimum_version 1.5.0

setup() {
  REPO_ROOT="$(git -C "${BATS_TEST_DIRNAME}" rev-parse --show-toplevel)"
  WORKFLOW="${REPO_ROOT}/.github/workflows/docker-manifest-merge.yml"
  yq -r '.jobs."docker-manifest-merge".steps[] | select(.id == "merge") | .run' "${WORKFLOW}" > "${BATS_TEST_TMPDIR}/merge.sh"
  yq -r '.jobs."docker-manifest-merge".steps[] | select(.name == "Sign the merged manifest with GitHub OIDC Token") | .run' "${WORKFLOW}" > "${BATS_TEST_TMPDIR}/sign.sh"
  yq -r '.jobs."docker-manifest-merge".steps[] | select(.name == "Verify the merged manifest signatures") | .run' "${WORKFLOW}" > "${BATS_TEST_TMPDIR}/verify.sh"

  mkdir -p "${BATS_TEST_TMPDIR}/bin"
  export PATH="${BATS_TEST_TMPDIR}/bin:${PATH}"
  export GITHUB_OUTPUT="${BATS_TEST_TMPDIR}/github-output"
  export DOCKER_CALLS="${BATS_TEST_TMPDIR}/docker-calls"
  export COSIGN_CALLS="${BATS_TEST_TMPDIR}/cosign-calls"
  DIGEST="sha256:$(printf 'b%.0s' {1..64})"
  export DIGEST

  cat > "${BATS_TEST_TMPDIR}/bin/docker" << 'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${DOCKER_CALLS}"
if [[ "${1:-}" == "buildx" && "${2:-}" == "imagetools" && "${3:-}" == "inspect" ]]; then
  printf '%s\n' "${MOCK_INSPECT_DIGEST:-${DIGEST}}"
fi
exit "${DOCKER_EXIT_CODE:-0}"
SH
  chmod +x "${BATS_TEST_TMPDIR}/bin/docker"

  cat > "${BATS_TEST_TMPDIR}/bin/cosign" << 'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${COSIGN_CALLS}"
exit "${COSIGN_EXIT_CODE:-0}"
SH
  chmod +x "${BATS_TEST_TMPDIR}/bin/cosign"
}

@test "Workflow uses pinned actions, least-privilege permissions, and safe defaults" {
  [ "$(yq -r '.permissions | length' "${WORKFLOW}")" -eq 0 ]
  [ "$(yq -r '.jobs."docker-manifest-merge".permissions.contents' "${WORKFLOW}")" = read ]
  [ "$(yq -r '.jobs."docker-manifest-merge".permissions.packages' "${WORKFLOW}")" = write ]
  [ "$(yq -r '.jobs."docker-manifest-merge".permissions."id-token"' "${WORKFLOW}")" = write ]
  [ "$(yq -r '.on.workflow_call.inputs."source-refs".required' "${WORKFLOW}")" = true ]
  [ "$(yq -r '.on.workflow_call.inputs.cosign.default' "${WORKFLOW}")" = false ]
  [ "$(yq -r '.on.workflow_call.inputs.inspect.default' "${WORKFLOW}")" = true ]

  while IFS= read -r uses_ref; do
    [[ "${uses_ref}" =~ @[a-f0-9]{40}$ ]]
  done < <(yq -r '.jobs."docker-manifest-merge".steps[] | select(has("uses")) | .uses' "${WORKFLOW}")
}

@test "Merge resolves full and relative source refs, creates manifest, and outputs digest" {
  tags=$'docker.io/example/app:sha-1234567\ndocker.io/example/app:latest'
  sources=$'docker.io/example/app:sha-1234567-amd64\n:sha-1234567-arm64\n@sha256:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc'

  run env IMAGE="docker.io/example/app" TAGS="${tags}" SOURCE_REFS="${sources}" bash -euo pipefail "${BATS_TEST_TMPDIR}/merge.sh"
  [ "${status}" -eq 0 ]

  mapfile -t calls < "${DOCKER_CALLS}"
  [ "${#calls[@]}" -eq 2 ]
  [ "${calls[0]}" = "buildx imagetools create --tag docker.io/example/app:sha-1234567 --tag docker.io/example/app:latest docker.io/example/app:sha-1234567-amd64 docker.io/example/app:sha-1234567-arm64 docker.io/example/app@sha256:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc" ]
  [ "${calls[1]}" = "buildx imagetools inspect --format {{.Manifest.Digest}} docker.io/example/app:sha-1234567" ]
  [ "$(cat "${GITHUB_OUTPUT}")" = "manifest-digest=${DIGEST}" ]
}

@test "Merge rejects empty tags, empty sources, flag-like refs, and malformed digests" {
  run env IMAGE="docker.io/example/app" TAGS="" SOURCE_REFS=":sha-1234567-amd64" bash -euo pipefail "${BATS_TEST_TMPDIR}/merge.sh"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"No target tags"* ]]

  run env IMAGE="docker.io/example/app" TAGS="docker.io/example/app:latest" SOURCE_REFS=$'  \n\t' bash -euo pipefail "${BATS_TEST_TMPDIR}/merge.sh"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"At least one source image reference"* ]]

  run env IMAGE="docker.io/example/app" TAGS="docker.io/example/app:latest" SOURCE_REFS="--file=/etc/passwd" bash -euo pipefail "${BATS_TEST_TMPDIR}/merge.sh"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"Invalid source image reference"* ]]

  run env IMAGE="docker.io/example/app" TAGS="--dry-run" SOURCE_REFS=":sha-1234567-amd64" bash -euo pipefail "${BATS_TEST_TMPDIR}/merge.sh"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"Invalid target tag"* ]]

  run env IMAGE="docker.io/example/app" TAGS="docker.io/example/app:latest" SOURCE_REFS=":sha-1234567-amd64" MOCK_INSPECT_DIGEST="not-a-digest" bash -euo pipefail "${BATS_TEST_TMPDIR}/merge.sh"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"Unexpected manifest digest"* ]]
}

@test "Cosign signs and verifies each merged tag pinned by manifest digest" {
  tags=$'docker.io/example/app:sha-1234567\ndocker.io/example/app:latest'

  run env TAGS="${tags}" DIGEST="${DIGEST}" bash -euo pipefail "${BATS_TEST_TMPDIR}/sign.sh"
  [ "${status}" -eq 0 ]

  mapfile -t sign_calls < "${COSIGN_CALLS}"
  [ "${#sign_calls[@]}" -eq 2 ]
  [ "${sign_calls[0]}" = "sign --yes docker.io/example/app:sha-1234567@${DIGEST}" ]
  [ "${sign_calls[1]}" = "sign --yes docker.io/example/app:latest@${DIGEST}" ]

  : > "${COSIGN_CALLS}"
  run env TAGS="${tags}" DIGEST="${DIGEST}" bash -euo pipefail "${BATS_TEST_TMPDIR}/verify.sh"
  [ "${status}" -eq 0 ]

  mapfile -t verify_calls < "${COSIGN_CALLS}"
  [ "${#verify_calls[@]}" -eq 2 ]
  [[ "${verify_calls[0]}" == *"verify --certificate-identity-regexp ^https://github\\.com/dceoy/gha-for-devops/\\.github/workflows/docker-manifest-merge\\.yml@(refs/.+|[0-9a-f]{40})\$ --certificate-oidc-issuer https://token.actions.githubusercontent.com docker.io/example/app:sha-1234567@${DIGEST}" ]]
  [[ "${verify_calls[1]}" == *"docker.io/example/app:latest@${DIGEST}" ]]
}
