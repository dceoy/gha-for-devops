#!/usr/bin/env bash
#
# Turn a scanner's SARIF file into the report for GitHub, write the job summary, and count the blocking findings.

set -euo pipefail

base="$(realpath --relative-to="${GITHUB_WORKSPACE}" "${BASE_PATH}")"
# Messages and snippets can quote matched code, so drop snippets and replace the messages of secret-detection rules.
jq -e --arg base "${base}" '
  if (.runs | length) != 1 or (.runs[0].results | type) != "array" then error("Invalid SARIF: expected one run with results") else . end
  | .runs[0] |= (
    (.tool.driver.rules // [] | map({key: .id, value: .defaultConfiguration.level}) | from_entries) as $levels
    | .results |= map(
      select((.suppressions // []) == [])
      | .level = (.level // $levels[.ruleId] // "warning" | if . == "none" then "note" else . end)
      | if .ruleId | test("secret|hard-?coded|credential|(api|private)[-_]?key"; "i") then .message = {text: "Possible hard-coded secret. The value is omitted."} else . end
      | .message.text = "\({error: "ERROR", warning: "WARNING", note: "INFO"}[.level]): \(.message.text)"
      | del(.. | objects | .snippet, .contextRegion)
      | .locations[]?.physicalLocation.artifactLocation |= (del(.uriBaseId)
        | if .uri | test("^(/|file:)") then . else .uri = (reduce ($base + "/" + .uri | split("/")[]) as $part ([];
          if $part == "" or $part == "." then . elif $part == ".." then .[:-1] else . + [$part] end) | join("/")) end)
    ))
' "${SARIF_FILE}" > "${REPORT}"

# Code scanning recognizes a finding by its fingerprint. The default one also covers the code after the flagged line,
# so a change nearby would report a finding again that someone already resolved.
fingerprints="$(jq -r '.runs[0].results[] | .ruleId as $rule | .locations[0].physicalLocation
    | "\(.region.startLine // 1)\t\($rule)\t\(.artifactLocation.uri // "")"' "${REPORT}" \
  | while IFS=$'\t' read -r line rule path; do
    printf -v file '%b' "${path//%/\\x}"
    hash="$({ sed -n "${line}p" -- "${file}" 2> /dev/null || true; } | tr -d '[:space:]' | sha256sum | cut -c1-16)"
    printf '%s\t%s\t%s\n' "${hash}" "${rule}" "${path}"
  done | awk -F'\t' '{print $1 ":" ++seen[$0]}')"
jq --rawfile fingerprints <(printf '%s' "${fingerprints}") '($fingerprints | split("\n")) as $f
  | .runs[0].results |= (to_entries | map(.value + {partialFingerprints: {primaryLocationLineHash: $f[.key]}}))
' "${REPORT}" > "${REPORT}.tmp"
mv "${REPORT}.tmp" "${REPORT}"

jq -r '.runs[0] | "\(.tool.driver.name): \(.results | length) findings"' "${REPORT}"
jq -r '.runs[0] | "### \(.tool.driver.name): \(.results | length) findings\(if (.results | length) > 1000 then " (first 1000)" else "" end)",
  if .results == [] then empty else "```text", (.results | sort_by({error: 0, warning: 1}[.level] // 2)[:1000][]
    | "\(.locations[0].physicalLocation | "\(.artifactLocation.uri):\(.region.startLine // 1)") \(.ruleId) \(.message.text[:500])"
    | gsub("[[:cntrl:]`]"; " ")), "```" end' "${REPORT}" >> "${GITHUB_STEP_SUMMARY}"

# Scanners skip code that they cannot parse or that exceeds a limit, and still succeed.
# Later lines of a message can quote code.
skipped="$(jq -r '[.runs[0].invocations[]?.toolExecutionNotifications[]? | select(.level // "warning" | IN("warning", "error"))
  | "\(.descriptor.id): \(.message.text | split("\n")[0])" | gsub("[[:cntrl:]`]"; " ") | .[:300]] | unique[]' "${REPORT}")"
if [[ -n "${skipped}" ]]; then
  echo "::warning::$(jq -r '.runs[0].tool.driver.name' "${REPORT}") could not scan all code. The job summary lists the reasons."
  printf '%s\n' '```text' "Not fully scanned:" "$(head -n 100 <<< "${skipped}")" '```' >> "${GITHUB_STEP_SUMMARY}"
fi

echo "blocking=$(jq --argjson levels "${BLOCKING_LEVELS}" '[.runs[0].results[] | select(IN(.level; $levels[]))] | length' "${REPORT}")" >> "${GITHUB_OUTPUT}"
