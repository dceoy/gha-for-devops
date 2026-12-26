#!/usr/bin/env bash
#
# Check the action's inputs and derive the settings that the later steps share.

set -euo pipefail

fail() {
  echo "::error::$1"
  exit 1
}

input() {
  jq -r --arg name "$1" '.[$name] // ""' <<< "${INPUTS}"
}

scanner="$(input scanner)"
supported="$(jq -cen --arg scanner "${scanner}" '
  ["config", "includes", "file-names", "exclude-rules", "exclude-cooldown-rules"] as $semgrep
  | {semgrep: $semgrep, opengrep: $semgrep, bearer: ["languages"], sonarqube: ["includes", "args"], trivy: ["config", "languages"]}[$scanner]
')" || fail "scanner must be semgrep, opengrep, bearer, sonarqube, or trivy."
unsupported="$(jq -r --argjson supported "${supported}" '
  to_entries | map(select((.value // "") != "").key) - $supported - ["scanner", "path", "fail-on", "report-to", "scan-id"] | join(", ")
' <<< "${INPUTS}")"
if [[ -n "${unsupported}" ]]; then
  fail "The ${scanner} scanner does not support these inputs: ${unsupported}."
fi

case "$(input exclude-cooldown-rules)" in
  '' | true | false) ;;
  *) fail "exclude-cooldown-rules must be true or false." ;;
esac

case "$(input fail-on)" in
  error) blocking_levels='["error"]' ;;
  warning) blocking_levels='["error","warning"]' ;;
  info) blocking_levels='["error","warning","note"]' ;;
  none) blocking_levels='[]' ;;
  *) fail "fail-on must be error, warning, info, or none." ;;
esac

report_to="$(input report-to)"
case "${report_to}" in
  code-scanning | pr-review) ;;
  auto)
    report_to=pr-review
    if [[ "${VISIBILITY}" == public ]]; then
      report_to=code-scanning
    fi
    ;;
  *) fail "report-to must be auto, code-scanning, or pr-review." ;;
esac
if [[ "${report_to}" == pr-review && -z "${PULL_REQUEST}" ]]; then
  report_to=
fi

scan_id="$(input scan-id)"
if [[ -n "${scan_id}" && ! "${scan_id}" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,99}$ ]]; then
  fail "scan-id must start with a letter or digit and contain only letters, digits, dots, underscores, and hyphens (at most 100)."
fi

scanner_tool=
case "${scanner}" in
  opengrep) scanner_tool="aqua:opengrep/opengrep@${OPENGREP_VERSION}" ;;
  bearer) scanner_tool="aqua:Bearer/bearer@${BEARER_VERSION}" ;;
esac
report_tool=
if [[ "${report_to}" == pr-review ]]; then
  report_tool="aqua:reviewdog/reviewdog@${REVIEWDOG_VERSION}"
fi
directory="$(mktemp -d "${RUNNER_TEMP}/sast.XXXXXX")"

# The category tells apart several scans by the same scanner in one commit. Arguments can hold private values, so only their hash is shown.
args="$(input args)"
category="$(jq -r --arg workflow "${WORKFLOW}" --arg args "${args:+$(sha256sum <<< "${args}" | cut -c1-12)}" '
  "\($workflow) / \(.path) / \([.config, .includes, ."file-names", .languages, $args] | map(select((. // "") != "")) | join(" "))"
  | gsub("\\s+"; " ")
' <<< "${INPUTS}")"
category="${scan_id:-${category}}"

{
  echo "directory=${directory}"
  echo "blocking-levels=${blocking_levels}"
  echo "report-to=${report_to}"
  echo "category=${category}"
  echo "scanner-tool=${scanner_tool}"
  echo "report-tool=${report_tool}"
} >> "${GITHUB_OUTPUT}"
