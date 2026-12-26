#!/usr/bin/env bash
#
# Scan the current directory with Semgrep or Opengrep, which share their command line and rules.

set -euo pipefail

case "${SCANNER}" in
  semgrep) command=(uvx semgrep scan --metrics off) tool_name='Semgrep OSS' ;;
  opengrep) command=(mise --no-config x "${TOOL}" -- opengrep scan) tool_name=opengrep ;;
esac

args=()
append_args() {
  local option="$1" value
  while IFS= read -r value; do
    if [[ -n "${value}" ]]; then
      args+=("${option}" "${value}")
    fi
  done <<< "$2"
}

append_args --config "${CONFIG:-p/default}"
if ((${#args[@]} == 0)); then
  # Without a rule source, Opengrep would send the project URL to the Semgrep Registry.
  echo "::error::The config input produced no entries."
  exit 1
fi
append_args --include "${INCLUDES}"
append_args --exclude-rule "${EXCLUDE_RULES}"
if [[ "${EXCLUDE_COOLDOWN_RULES}" == true ]]; then
  args+=(
    --exclude-rule package_managers.bun.bun-missing-minimum-release-age.bun-missing-minimum-release-age
    --exclude-rule package_managers.dependabot.dependabot-missing-cooldown.dependabot-missing-cooldown
    --exclude-rule package_managers.npm.npm-missing-minimum-release-age.npm-missing-minimum-release-age
    --exclude-rule package_managers.pnpm.pnpm-missing-minimum-release-age.pnpm-minimum-release-age
    --exclude-rule package_managers.poetry.poetry-missing-solver-min-release-age.poetry-missing-solver-min-release-age
    --exclude-rule package_managers.renovate.renovate-missing-minimum-release-age.renovate-missing-minimum-release-age
    --exclude-rule package_managers.ruby.bundler-gemfile-missing-cooldown.bundler-gemfile-missing-cooldown
    --exclude-rule package_managers.uv.uv-missing-dependency-cooldown.uv-missing-dependency-cooldown
    --exclude-rule package_managers.yarn.yarn-missing-minimal-age-gate.yarn-missing-minimal-age-gate
  )
fi

targets=(.)
if [[ -n "${FILE_NAMES}" ]]; then
  mapfile -t files < <(grep . <<< "${FILE_NAMES}")
  if ((${#files[@]} == 0)); then
    echo "::error::The file-names input produced no entries."
    exit 1
  fi
  mapfile -d '' -t targets < <(git ls-files -z -- "${files[@]}")
  wait "$!" # Fail when git fails, which is not the same as an empty match.
  if ((${#targets[@]} == 0)); then
    echo "No tracked files matched file-names; skipping the scan."
    jq -n --arg name "${tool_name}" '{version: "2.1.0", runs: [{tool: {driver: {name: $name}}, results: []}]}' > "${SARIF_FILE}"
    exit 0
  fi
fi

"${command[@]}" --sarif-output "${SARIF_FILE}.raw" "${args[@]}" -- "${targets[@]}"

# Two curl rules parse every run: snippet as Bash, so non-Bash steps (for example shell: python {0}) and some valid Bash
# produce a parse notification on every run, although the rules still run. Drop only those notifications.
jq '
  "(yaml\\.github-actions\\.security\\.curl-eval\\.curl-eval|yaml\\.github-actions\\.security\\.gha-curl-pipe-shell\\.gha-curl-pipe-shell)" as $rules
  | del(.runs[].invocations[]?.toolExecutionNotifications[]? | select(
      (.descriptor.id == "Syntax error"
        and (.message.text // "" | test("When parsing a snippet as Bash for metavariable-pattern in rule \u0027\($rules)\u0027,")))
      or (.descriptor.id == "Internal matching error"
        and (.message.text // "" | test("rule \($rules): metavariable-pattern failed when parsing \\$SHELL\u0027s content as Bash")))
    ))
' "${SARIF_FILE}.raw" > "${SARIF_FILE}"
