#!/usr/bin/env bats

bats_require_minimum_version 1.5.0

setup() {
  REPO_ROOT="$(git -C "${BATS_TEST_DIRNAME}" rev-parse --show-toplevel)"
  WORKFLOW="${REPO_ROOT}/.github/workflows/docker-manifest-merge.yml"
  yq -r '.jobs."docker-manifest-merge".steps[] | select(.id == "merge") | .run' "${WORKFLOW}" > "${BATS_TEST_TMPDIR}/merge.sh"
  yq -r '.jobs."docker-manifest-merge".steps[] | select(.name == "Inspect the merged manifest") | .run' "${WORKFLOW}" > "${BATS_TEST_TMPDIR}/inspect.sh"
  yq -r '.jobs."docker-manifest-sign".steps[] | select(.name == "Validate merged manifest tags and digest") | .run' "${WORKFLOW}" > "${BATS_TEST_TMPDIR}/sign-validate.sh"
  yq -r '.jobs."docker-manifest-sign".steps[] | select(.name == "Sign the merged manifest with GitHub OIDC Token") | .run' "${WORKFLOW}" > "${BATS_TEST_TMPDIR}/sign.sh"
  yq -r '.jobs."docker-manifest-sign".steps[] | select(.name == "Verify the merged manifest signatures") | .run' "${WORKFLOW}" > "${BATS_TEST_TMPDIR}/verify.sh"

  mkdir -p "${BATS_TEST_TMPDIR}/bin"
  export PATH="${BATS_TEST_TMPDIR}/bin:${PATH}"
  export GITHUB_OUTPUT="${BATS_TEST_TMPDIR}/github-output"
  export DOCKER_CALLS="${BATS_TEST_TMPDIR}/docker-calls"
  export COSIGN_CALLS="${BATS_TEST_TMPDIR}/cosign-calls"
  DIGEST="sha256:$(printf 'b%.0s' {1..64})"
  export DIGEST
  TAG_DIGEST="sha256:$(printf 'c%.0s' {1..64})"
  export TAG_DIGEST

  cat > "${BATS_TEST_TMPDIR}/bin/docker" << 'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${DOCKER_CALLS}"
if [[ "${1:-}" == "buildx" && "${2:-}" == "imagetools" && "${3:-}" == "create" ]]; then
  prev_arg=""
  for arg in "$@"; do
    if [[ "${prev_arg}" == "--metadata-file" ]]; then
      if [[ -n "${MOCK_METADATA_CONTENT+x}" ]]; then
        printf '%s' "${MOCK_METADATA_CONTENT}" > "${arg}"
      elif [[ "${MOCK_SKIP_METADATA:-}" != "1" ]]; then
        printf '{"containerimage.descriptor":{"mediaType":"application/vnd.oci.image.index.v1+json","digest":"%s","size":4654},"image.name":"docker.io/example/app"}\n' "${MOCK_CREATE_DIGEST-${DIGEST}}" > "${arg}"
      fi
    fi
    prev_arg="${arg}"
  done
elif [[ "${1:-}" == "buildx" && "${2:-}" == "imagetools" && "${3:-}" == "inspect" && -n "${MOCK_TAG_DIGEST:-}" ]]; then
  printf '{"Manifest":{"Digest":"%s"}}\n' "${MOCK_TAG_DIGEST}"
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

@test "Workflow uses pinned actions, least-privilege permissions, an OIDC-separated signing job, and safe defaults" {
  [ "$(yq -r '.permissions | length' "${WORKFLOW}")" -eq 0 ]
  [ "$(yq -r '.jobs."docker-manifest-merge".permissions.contents' "${WORKFLOW}")" = read ]
  [ "$(yq -r '.jobs."docker-manifest-merge".permissions.packages' "${WORKFLOW}")" = write ]
  [ "$(yq -r '.jobs."docker-manifest-merge".permissions."id-token"' "${WORKFLOW}")" = "null" ]
  [ "$(yq -r '.jobs."docker-manifest-sign".permissions.contents' "${WORKFLOW}")" = read ]
  [ "$(yq -r '.jobs."docker-manifest-sign".permissions.packages' "${WORKFLOW}")" = write ]
  [ "$(yq -r '.jobs."docker-manifest-sign".permissions."id-token"' "${WORKFLOW}")" = write ]
  [ "$(yq -r '[.jobs | to_entries[] | select(.value.permissions."id-token" == "write") | .key] | .[0]' "${WORKFLOW}")" = "docker-manifest-sign" ]
  [ "$(yq -r '[.jobs | to_entries[] | select(.value.permissions."id-token" == "write") | .key] | length' "${WORKFLOW}")" -eq 1 ]
  [ "$(yq -r '.jobs."docker-manifest-sign".if' "${WORKFLOW}")" = "inputs.cosign" ]
  [ "$(yq -r '.jobs."docker-manifest-sign".needs' "${WORKFLOW}")" = "docker-manifest-merge" ]
  # shellcheck disable=SC2016
  [ "$(yq -r '.jobs."docker-manifest-sign".steps[] | select(.name == "Validate merged manifest tags and digest") | .env.TAGS' "${WORKFLOW}")" = '${{ needs.docker-manifest-merge.outputs.tags }}' ]
  # shellcheck disable=SC2016
  [ "$(yq -r '.jobs."docker-manifest-sign".steps[] | select(.name == "Validate merged manifest tags and digest") | .env.DIGEST' "${WORKFLOW}")" = '${{ needs.docker-manifest-merge.outputs.manifest-digest }}' ]
  # shellcheck disable=SC2016
  [ "$(yq -r '.jobs."docker-manifest-sign".steps[] | select(.name == "Sign the merged manifest with GitHub OIDC Token") | .env.DIGEST' "${WORKFLOW}")" = '${{ needs.docker-manifest-merge.outputs.manifest-digest }}' ]
  # shellcheck disable=SC2016
  [ "$(yq -r '.jobs."docker-manifest-sign".steps[] | select(.name == "Verify the merged manifest signatures") | .env.DIGEST' "${WORKFLOW}")" = '${{ needs.docker-manifest-merge.outputs.manifest-digest }}' ]
  # shellcheck disable=SC2016
  [ "$(yq -r '.on.workflow_call.outputs."metadata-json".value' "${WORKFLOW}")" = '${{ jobs.docker-manifest-merge.outputs.metadata-json }}' ]
  # shellcheck disable=SC2016
  [ "$(yq -r '.on.workflow_call.outputs."manifest-digest".value' "${WORKFLOW}")" = '${{ jobs.docker-manifest-merge.outputs.manifest-digest }}' ]
  # shellcheck disable=SC2016
  [ "$(yq -r '.on.workflow_call.outputs."image-ref".value' "${WORKFLOW}")" = '${{ jobs.docker-manifest-merge.outputs.image-ref }}' ]
  [ "$(yq -r '.on.workflow_call.inputs."source-refs".required' "${WORKFLOW}")" = true ]
  [ "$(yq -r '.on.workflow_call.inputs.cosign.default' "${WORKFLOW}")" = false ]
  [ "$(yq -r '.on.workflow_call.inputs.inspect.default' "${WORKFLOW}")" = true ]

  merge_step_names="$(yq -r '.jobs."docker-manifest-merge".steps[].name' "${WORKFLOW}")"
  run grep -qx 'Install cosign' <<< "${merge_step_names}"
  [ "${status}" -ne 0 ]
  run grep -qx 'Sign the merged manifest with GitHub OIDC Token' <<< "${merge_step_names}"
  [ "${status}" -ne 0 ]
  run grep -qx 'Verify the merged manifest signatures' <<< "${merge_step_names}"
  [ "${status}" -ne 0 ]

  sign_step_names="$(yq -r '.jobs."docker-manifest-sign".steps[].name' "${WORKFLOW}")"
  grep -qx 'Validate merged manifest tags and digest' <<< "${sign_step_names}"
  grep -qx 'Install cosign' <<< "${sign_step_names}"
  grep -qx 'Sign the merged manifest with GitHub OIDC Token' <<< "${sign_step_names}"
  grep -qx 'Verify the merged manifest signatures' <<< "${sign_step_names}"
  [[ "${sign_step_names}" == "Validate merged manifest tags and digest"* ]]

  merge_run="$(yq -r '.jobs."docker-manifest-merge".steps[] | select(.id == "merge") | .run' "${WORKFLOW}")"
  [[ "${merge_run}" == *'imagetools create --metadata-file'* ]]
  [[ "${merge_run}" != *"imagetools inspect"* ]]

  [ "$(yq -r '.jobs."docker-manifest-merge".steps[] | select(.name == "Inspect the merged manifest") | .if' "${WORKFLOW}")" = "inputs.inspect" ]
  [ "$(yq -r '.jobs."docker-manifest-merge".steps[] | select(.name == "Inspect the merged manifest") | ."continue-on-error"' "${WORKFLOW}")" = "true" ]
  inspect_run="$(yq -r '.jobs."docker-manifest-merge".steps[] | select(.name == "Inspect the merged manifest") | .run' "${WORKFLOW}")"
  # shellcheck disable=SC2016
  [[ "${inspect_run}" == *'@${DIGEST}'* ]]

  while IFS= read -r uses_ref; do
    [[ "${uses_ref}" =~ @[a-f0-9]{40}$ ]]
  done < <(yq -r '.jobs[].steps[] | select(has("uses")) | .uses' "${WORKFLOW}")
}

@test "Merge resolves full and relative source refs, creates manifest, and outputs digest" {
  tags=$'docker.io/example/app:sha-1234567\ndocker.io/example/app:latest'
  sources=$'docker.io/example/app:sha-1234567-amd64\n:sha-1234567-arm64\n@sha256:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc'

  run env IMAGE="docker.io/example/app" TAGS="${tags}" SOURCE_REFS="${sources}" bash -euo pipefail "${BATS_TEST_TMPDIR}/merge.sh"
  [ "${status}" -eq 0 ]

  mapfile -t calls < "${DOCKER_CALLS}"
  [ "${#calls[@]}" -eq 1 ]
  [[ "${calls[0]}" == "buildx imagetools create --metadata-file "*"--tag docker.io/example/app:sha-1234567 --tag docker.io/example/app:latest docker.io/example/app:sha-1234567-amd64 docker.io/example/app:sha-1234567-arm64 docker.io/example/app@sha256:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc" ]]
  grep -qx "manifest-digest=${DIGEST}" "${GITHUB_OUTPUT}"
  grep -qx 'docker.io/example/app:sha-1234567' "${GITHUB_OUTPUT}"
  grep -qx 'docker.io/example/app:latest' "${GITHUB_OUTPUT}"
}

@test "Merge outputs the create-result digest without inspecting the mutable primary tag" {
  tags=$'docker.io/example/app:sha-1234567\ndocker.io/example/app:latest'

  run env IMAGE="docker.io/example/app" TAGS="${tags}" SOURCE_REFS=":sha-1234567-amd64" MOCK_CREATE_DIGEST="${DIGEST}" MOCK_TAG_DIGEST="${TAG_DIGEST}" bash -euo pipefail "${BATS_TEST_TMPDIR}/merge.sh"
  [ "${status}" -eq 0 ]
  grep -qx "manifest-digest=${DIGEST}" "${GITHUB_OUTPUT}"
  run grep -q "${TAG_DIGEST}" "${GITHUB_OUTPUT}"
  [ "${status}" -ne 0 ]

  run env PRIMARY_TAG="docker.io/example/app:latest" DIGEST="${DIGEST}" bash -euo pipefail "${BATS_TEST_TMPDIR}/inspect.sh"
  [ "${status}" -eq 0 ]

  mapfile -t calls < "${DOCKER_CALLS}"
  [ "${#calls[@]}" -eq 2 ]
  [[ "${calls[0]}" == *"imagetools create --metadata-file"* ]]
  [ "${calls[1]}" = "buildx imagetools inspect docker.io/example/app:latest@${DIGEST}" ]
}

@test "Merge lowercases mixed-case IMAGE when resolving relative source refs" {
  tags=$'ghcr.io/myorg/myapp:sha-1234567'
  sources=$':sha-1234567-amd64\n@sha256:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc'

  run env IMAGE="ghcr.io/MyOrg/MyApp" TAGS="${tags}" SOURCE_REFS="${sources}" bash -euo pipefail "${BATS_TEST_TMPDIR}/merge.sh"
  [ "${status}" -eq 0 ]

  mapfile -t calls < "${DOCKER_CALLS}"
  [ "${#calls[@]}" -eq 1 ]
  [[ "${calls[0]}" == "buildx imagetools create --metadata-file "*"--tag ghcr.io/myorg/myapp:sha-1234567 ghcr.io/myorg/myapp:sha-1234567-amd64 ghcr.io/myorg/myapp@sha256:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc" ]]
  grep -qx "manifest-digest=${DIGEST}" "${GITHUB_OUTPUT}"
}

@test "Merge rejects empty tags, empty sources, flag-like refs, and malformed or missing create metadata" {
  run env IMAGE="docker.io/example/app" TAGS="" SOURCE_REFS=":sha-1234567-amd64" bash -euo pipefail "${BATS_TEST_TMPDIR}/merge.sh"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"No target tags"* ]]
  [ ! -e "${DOCKER_CALLS}" ]

  run env IMAGE="docker.io/example/app" TAGS="docker.io/example/app:latest" SOURCE_REFS=$'  \n\t' bash -euo pipefail "${BATS_TEST_TMPDIR}/merge.sh"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"At least one source image reference"* ]]
  [ ! -e "${DOCKER_CALLS}" ]

  run env IMAGE="docker.io/example/app" TAGS="docker.io/example/app:latest" SOURCE_REFS="--file=/etc/passwd" bash -euo pipefail "${BATS_TEST_TMPDIR}/merge.sh"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"Invalid source image reference"* ]]
  [ ! -e "${DOCKER_CALLS}" ]

  run env IMAGE="docker.io/example/app" TAGS="--dry-run" SOURCE_REFS=":sha-1234567-amd64" bash -euo pipefail "${BATS_TEST_TMPDIR}/merge.sh"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"Invalid target tag"* ]]
  [ ! -e "${DOCKER_CALLS}" ]

  run env IMAGE="docker.io/example/app" TAGS="docker.io/example/app:latest" SOURCE_REFS=":sha-1234567-amd64" MOCK_CREATE_DIGEST="not-a-digest" bash -euo pipefail "${BATS_TEST_TMPDIR}/merge.sh"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"Unexpected manifest digest for docker.io/example/app:latest: not-a-digest"* ]]
  [ ! -e "${GITHUB_OUTPUT}" ]

  run env IMAGE="docker.io/example/app" TAGS="docker.io/example/app:latest" SOURCE_REFS=":sha-1234567-amd64" MOCK_CREATE_DIGEST="" bash -euo pipefail "${BATS_TEST_TMPDIR}/merge.sh"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"Unexpected manifest digest"* ]]
  [ ! -e "${GITHUB_OUTPUT}" ]

  run env IMAGE="docker.io/example/app" TAGS="docker.io/example/app:latest" SOURCE_REFS=":sha-1234567-amd64" MOCK_METADATA_CONTENT='not json' bash -euo pipefail "${BATS_TEST_TMPDIR}/merge.sh"
  [ "${status}" -ne 0 ]
  [ ! -e "${GITHUB_OUTPUT}" ]

  run env IMAGE="docker.io/example/app" TAGS="docker.io/example/app:latest" SOURCE_REFS=":sha-1234567-amd64" MOCK_METADATA_CONTENT='{}' bash -euo pipefail "${BATS_TEST_TMPDIR}/merge.sh"
  [ "${status}" -ne 0 ]
  [ ! -e "${GITHUB_OUTPUT}" ]

  run env IMAGE="docker.io/example/app" TAGS="docker.io/example/app:latest" SOURCE_REFS=":sha-1234567-amd64" MOCK_SKIP_METADATA=1 bash -euo pipefail "${BATS_TEST_TMPDIR}/merge.sh"
  [ "${status}" -ne 0 ]
  [ ! -e "${GITHUB_OUTPUT}" ]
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

@test "Signing validation fails closed on empty or blank tags and on invalid or empty digest" {
  run env TAGS="" DIGEST="${DIGEST}" bash -euo pipefail "${BATS_TEST_TMPDIR}/sign-validate.sh"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"No target tags"* ]]
  [ ! -e "${COSIGN_CALLS}" ]

  run env TAGS=$'  \n\t' DIGEST="${DIGEST}" bash -euo pipefail "${BATS_TEST_TMPDIR}/sign-validate.sh"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"No target tags"* ]]
  [ ! -e "${COSIGN_CALLS}" ]

  run env TAGS="docker.io/example/app:latest" DIGEST="not-a-digest" bash -euo pipefail "${BATS_TEST_TMPDIR}/sign-validate.sh"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"Invalid manifest digest"* ]]
  [ ! -e "${COSIGN_CALLS}" ]

  run env TAGS="docker.io/example/app:latest" DIGEST="" bash -euo pipefail "${BATS_TEST_TMPDIR}/sign-validate.sh"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"Invalid manifest digest"* ]]
  [ ! -e "${COSIGN_CALLS}" ]

  run env TAGS="docker.io/example/app:latest" DIGEST="${DIGEST}" bash -euo pipefail "${BATS_TEST_TMPDIR}/sign-validate.sh"
  [ "${status}" -eq 0 ]
  [ ! -e "${COSIGN_CALLS}" ]
}

@test "Merge, inspect, and Cosign propagate command failures without writing outputs" {
  tags=$'docker.io/example/app:sha-1234567'

  run env IMAGE="docker.io/example/app" TAGS="${tags}" SOURCE_REFS=":sha-1234567-amd64" DOCKER_EXIT_CODE=1 bash -euo pipefail "${BATS_TEST_TMPDIR}/merge.sh"
  [ "${status}" -eq 1 ]
  [ ! -e "${GITHUB_OUTPUT}" ]

  run env PRIMARY_TAG="${tags}" DIGEST="${DIGEST}" DOCKER_EXIT_CODE=1 bash -euo pipefail "${BATS_TEST_TMPDIR}/inspect.sh"
  [ "${status}" -eq 1 ]

  run env TAGS="${tags}" DIGEST="${DIGEST}" COSIGN_EXIT_CODE=1 bash -euo pipefail "${BATS_TEST_TMPDIR}/sign.sh"
  [ "${status}" -eq 1 ]

  run env TAGS="${tags}" DIGEST="${DIGEST}" COSIGN_EXIT_CODE=1 bash -euo pipefail "${BATS_TEST_TMPDIR}/verify.sh"
  [ "${status}" -eq 1 ]
}
