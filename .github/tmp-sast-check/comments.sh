#!/usr/bin/env bash
# Compare the scans that own this pull request's reviewdog comments, one name per comment, with the arguments.
set -euo pipefail
owners="$(gh api --paginate "repos/${GITHUB_REPOSITORY}/pulls/${PR}/comments" \
  | jq -r '.[].body | capture("__reviewdog__:(?<meta>[^ ]+) -->").meta | @base64d | capture("(?<name>(opengrep / )?live-[a-z]+)").name' | sort | paste -sd ',')"
echo "::notice::${STEP}: comments of [${owners}]"
[[ "${owners}" == "${EXPECTED}" ]]
