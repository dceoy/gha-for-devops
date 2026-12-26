#!/usr/bin/env bash
#
# Scan the current directory with Bearer.

set -euo pipefail

rules="${DIRECTORY}/bearer-rules"
report="${DIRECTORY}/bearer.json"

# Without pinned rules, Bearer asks api.cycode.com for the latest ones at run time.
git clone --quiet --depth 1 --branch "${BEARER_RULES_VERSION}" https://github.com/Bearer/bearer-rules.git "${rules}"

# The flags keep a repository's bearer.yml from switching off SAST, hiding severities or findings in unchanged code, timing out on trace logs, or changing the report; its skip-path and skip-rule still apply.
# --quiet also returns a valid empty report when there is nothing to scan.
mise --no-config x "${TOOL}" -- bearer scan --scanner sast --report security --diff=false --log-level info --quiet --disable-version-check --disable-default-rules --external-rule-dir "${rules}/rules" \
  --language "${LANGUAGES}" --severity critical,high,medium,low,warning --exit-code 0 --format jsonv2 --output "${report}" .

# Bearer exits with 0 even when it could not scan some files, for example after a timeout or a crash.
jq -r '.errors[]? | "::error::Bearer could not scan \(.filename): \(.error). To leave the file out, add it to skip-path in bearer.yml." | gsub("[[:cntrl:]]"; " ")' "${report}"
jq -e '(.errors // []) == []' "${report}" > /dev/null

# Bearer's own SARIF report marks every finding as an error.
jq '(.findings // []) as $findings | {version: "2.1.0", runs: [{
  tool: {driver: {name: "Bearer", rules: ($findings | unique_by(.id) | map({id, name: .id, shortDescription: {text: .title}, help: {text: .description, markdown: .description}}))}},
  results: ($findings | map({
    ruleId: .id,
    level: ({critical: "error", high: "error", medium: "warning"}[.severity] // "note"),
    message: {text: .title},
    locations: [{physicalLocation: {
      artifactLocation: {uri: (.filename | split("/") | map(@uri) | join("/"))},
      region: {startLine: .sink.start, startColumn: .sink.column.start, endLine: .sink.end, endColumn: .sink.column.end}
    }}]
  }))
}]}' "${report}" > "${SARIF_FILE}"
