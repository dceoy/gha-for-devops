#!/usr/bin/env bats

@test "Jobs that call a reusable workflow are named after the called workflow file" {
  local file job uses count=0
  for file in "${BATS_TEST_DIRNAME}"/../../workflows/*.yml; do
    while read -r job uses; do
      uses="${uses%%@*}"
      echo "${file##*/}: job ${job} calls ${uses}"
      [ "${job}" = "$(basename "${uses}" .yml)" ]
      count=$((count + 1))
    done < <(yq -r '.jobs | to_entries | .[] | select(.value | has("uses")) | .key + " " + .value.uses' "${file}")
  done
  [ "${count}" -gt 0 ]
}
