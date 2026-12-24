#!/usr/bin/env bats

bats_require_minimum_version 1.5.0

setup() {
  REPO_ROOT="$(git -C "${BATS_TEST_DIRNAME}" rev-parse --show-toplevel)"
  WORKFLOW="${REPO_ROOT}/.github/workflows/sast-scan.yml"
  export RUNNER_TEMP="${BATS_TEST_TMPDIR}" GITHUB_REPOSITORY=o/r GITHUB_STEP_SUMMARY="${BATS_TEST_TMPDIR}/summary"
  export GITHUB_OUTPUT="${BATS_TEST_TMPDIR}/output" CALLS="${BATS_TEST_TMPDIR}/calls" HEAD_SHA=head PR_NUMBER=7
  WORK="${RUNNER_TEMP}/sast-pr-comment"
  mkdir -p "${WORK}" "${BATS_TEST_TMPDIR}/bin"
  : > "${GITHUB_STEP_SUMMARY}"
  : > "${GITHUB_OUTPUT}"
  : > "${CALLS}"
  # app.py: lines 1-3 and 11-12 are in the diff.
  jq -n '[{filename: "app.py", patch: "@@ -1,2 +1,3 @@ def x\n context\n+added\n-removed\n context\n@@ -9,1 +11,2 @@\n context\n+added\n\\ No newline at end of file"}]' > "${WORK}/files.json"
  echo '[]' | tee "${WORK}/shifted.json" "${WORK}/review-comments.json" > "${WORK}/issue-comments.json"
}

step() {
  STEP_NAME="$1" yq -r '.jobs."pr-comment".steps[] | select(.name == strenv(STEP_NAME)) | .run' "${WORKFLOW}" > "${BATS_TEST_TMPDIR}/step.sh"
  shift
  run env MAX_INLINE=20 GITHUB_WORKFLOW=CI PACKAGE_PATH=. "INCLUDES=${INCLUDES:-*.py}" "PATH=${BATS_TEST_TMPDIR}/bin:${PATH}" "$@" bash -euo pipefail "${BATS_TEST_TMPDIR}/step.sh"
}

plan() {
  step "Plan comment changes" "$@"
  [ "${status}" -eq 0 ]
}

# finding RULE LINE [SEVERITY] [MESSAGE] [PATH] [CODE]
finding() {
  jq -nc '{code: ($ARGS.positional[5] // "c\($ARGS.positional[1])"), rule: $ARGS.positional[0], line: ($ARGS.positional[1] | tonumber), severity: ($ARGS.positional[2] // "ERROR"),
    message: ($ARGS.positional[3] // "msg"), path: ($ARGS.positional[4] // "app.py")}' --args "$@"
}

# scan SCANNER [FINDING...]
scan() {
  local scanner="$1"
  shift
  printf '%s\n' "$@" | jq -sc --arg scanner "${scanner}" '{scanner: $scanner, commit: "merge", findings: .}'
}

scans() {
  printf '%s\n' "$@" | jq -s . > "${WORK}/scans.json"
}

# Store the planned comments as if GitHub had them.
publish() {
  jq '[.review.comments[] | {id: 1, path, line, body, user: {login: "github-actions[bot]"}}] | to_entries | map(.value + {id: (.key + 1)})' "${WORK}/plan.json" > "${WORK}/review-comments.json"
  jq 'if .summary then [{id: 90, body: .summary.body, user: {login: "github-actions[bot]"}}] else [] end' "${WORK}/plan.json" > "${WORK}/issue-comments.json"
}

data() {
  jq -r "$1" "${WORK}/plan.json" | grep -o '<!-- sast-[a-z]* {.*} -->' | sed -E 's/^<!-- sast-[a-z]* //; s/ -->$//'
}

@test "Only the comment job can write, and only on same-repository pull requests" {
  [ "$(yq -r '.permissions | length' "${WORKFLOW}")" = 0 ]
  [ "$(yq -o=json -I=0 '.jobs."pr-comment".permissions' "${WORKFLOW}")" = '{"contents":"read","pull-requests":"write"}' ]
  [ "$(grep -Fc 'pull-requests: write' "${WORKFLOW}")" -eq 1 ]
  [[ "$(yq -r '.jobs."pr-comment".if' "${WORKFLOW}")" == *"github.event_name == 'pull_request'"* ]]
  [[ "$(yq -r '.jobs."pr-comment".if' "${WORKFLOW}")" == *"github.event.pull_request.head.repo.full_name == github.repository"* ]]
  [ "$(yq -r '.jobs."pr-comment".concurrency.queue' "${WORKFLOW}")" = max ]
  local job
  for job in semgrep opengrep sonarqube; do
    [ "$(yq -r ".jobs.\"pr-comment\".steps[0].env.${job^^}_RESULTS" "${WORKFLOW}")" = "\${{ needs.${job}-scan.outputs.results }}" ]
  done
}

@test "Findings on diff lines share one review and the others go to the summary comment" {
  scans "$(scan Semgrep "$(finding r1 2)" "$(finding r2 12 WARNING)" "$(finding r3 5)" "$(finding r4 1 INFO msg other.py)")"
  plan
  jq -e '.review.commit_id == "head" and .review.event == "COMMENT" and ([.review.comments[] | [.path, .line, .side]] == [["app.py", 2, "RIGHT"], ["app.py", 12, "RIGHT"]])' "${WORK}/plan.json"
  [ "$(data .summary.body | jq -c '[.total, [.findings[] | .rule]]')" = '[2,["r3","r4"]]' ]
  [ "$(data '.review.comments[0].body' | jq -c .)" = '{"rule":"r1","severity":"ERROR","path":"app.py","line":2,"code":"c2","message":"msg","scanners":["Semgrep"],"occurrence":0,"status":"open","scope":"CI: . (*.py)"}' ]
}

@test "No findings change nothing on the pull request" {
  scans "$(scan Semgrep)" "$(scan Opengrep)"
  plan
  jq -e '.review == null and .updates == [] and .summary == null' "${WORK}/plan.json"
  grep -Fxq 'SAST pull request comments: 0 inline, 0 in the summary comment' "${GITHUB_STEP_SUMMARY}"
}

@test "Equal findings from two scanners become one comment and re-runs do not repeat it" {
  scans "$(scan Semgrep "$(finding r1 2 WARNING)" "$(finding r3 5)")" "$(scan Opengrep "$(finding r1 2)")"
  plan
  jq -e '.review.comments | length == 1 and (.[0].body | contains("**SAST ERROR** (Opengrep, Semgrep)"))' "${WORK}/plan.json"
  publish
  plan
  jq -e '.review == null and .updates == [] and .summary == null' "${WORK}/plan.json"
}

@test "Fixed findings are marked resolved and reopened in place" {
  scans "$(scan Semgrep "$(finding r1 2)" "$(finding r3 5)")"
  plan
  publish
  scans "$(scan Semgrep)"
  plan
  jq -e '.review == null and (.updates | length == 1) and (.updates[0].body | startswith("**Resolved:**"))' "${WORK}/plan.json"
  [ "$(data '.updates[0].body' | jq -r .status)" = resolved ]
  jq -e '.summary.id == 90 and (.summary.body | contains("None in the latest scan."))' "${WORK}/plan.json"
  jq --slurpfile plan "${WORK}/plan.json" '.[0].body = $plan[0].updates[0].body' "${WORK}/review-comments.json" > "${WORK}/new.json"
  mv "${WORK}/new.json" "${WORK}/review-comments.json"
  plan
  jq -e '.updates == []' "${WORK}/plan.json"
  scans "$(scan Semgrep "$(finding r1 2)")"
  plan
  jq -e '.review == null and (.updates | length == 1) and (.updates[0].body | startswith("**SAST ERROR**"))' "${WORK}/plan.json"
}

@test "Comments of a scanner without results stay untouched" {
  scans "$(scan Semgrep "$(finding r1 2)" "$(finding r3 5)")"
  plan
  publish
  scans "$(scan SonarQube)"
  plan
  jq -e '.updates == [] and .summary == null' "${WORK}/plan.json"
}

@test "A commented finding is not posted again when GitHub marks its comment outdated or its code moves" {
  scans "$(scan Semgrep "$(finding r1 2 ERROR msg app.py same)" "$(finding r1 3 ERROR msg app.py same)")"
  plan
  jq -e '.review.comments | length == 2' "${WORK}/plan.json"
  publish
  jq 'map(.line = null)' "${WORK}/review-comments.json" > "${WORK}/new.json"
  mv "${WORK}/new.json" "${WORK}/review-comments.json"
  plan
  jq -e '.review == null and .updates == [] and .summary == null' "${WORK}/plan.json"
  # Moved to lines outside the diff: only the stored line numbers change.
  scans "$(scan Semgrep "$(finding r1 40 ERROR msg app.py same)" "$(finding r1 50 ERROR msg app.py same)")"
  plan
  jq -e '.review == null and .summary == null and [.updates[].id] == [1, 2] and all(.updates[]; .body | startswith("**SAST ERROR**"))' "${WORK}/plan.json"
  # Changed code is a new finding.
  scans "$(scan Semgrep "$(finding r1 2 ERROR msg app.py changed)")"
  plan
  jq -e '(.review.comments | length == 1) and all(.updates[]; .body | startswith("**Resolved:**"))' "${WORK}/plan.json"
}

@test "A commented finding stays open when the base branch also changes its file" {
  scans "$(scan Semgrep "$(finding r1 2)")"
  plan
  publish
  echo '["app.py"]' > "${WORK}/shifted.json"
  plan
  jq -e '.review == null and .updates == [] and .summary == null' "${WORK}/plan.json"
}

@test "Truncated results never mark a comment as resolved" {
  scans "$(scan Semgrep "$(finding r1 2)")"
  plan
  publish
  scans "$(scan Semgrep | jq -c '.truncated = true')"
  plan
  jq -e '.updates == []' "${WORK}/plan.json"
}

@test "Calls with different scopes keep their comments apart and do not repeat a finding" {
  scans "$(scan Semgrep "$(finding r1 2)" "$(finding r3 5)")"
  plan
  publish
  INCLUDES='*.sh' plan
  jq -e '.review == null and .updates == [] and .summary.id == null and (.summary.body | contains("r3"))' "${WORK}/plan.json"
  scans "$(scan Semgrep)"
  INCLUDES='*.sh' plan
  jq -e '.review == null and .updates == [] and .summary == null' "${WORK}/plan.json"
}

@test "Comments and markers written by other users are ignored" {
  scans "$(scan Semgrep "$(finding r1 2)")"
  plan
  publish
  jq '.[0].user.login = "mallory"' "${WORK}/review-comments.json" > "${WORK}/new.json"
  mv "${WORK}/new.json" "${WORK}/review-comments.json"
  plan
  jq -e '.updates == [] and (.review.comments | length == 1)' "${WORK}/plan.json"
}

@test "Inline comments are limited by severity and include the already open ones" {
  scans "$(scan Semgrep "$(finding r1 2 INFO)" "$(finding r2 2 WARNING)" "$(finding r3 2 ERROR)")"
  plan MAX_INLINE=2
  jq -e '[.review.comments[].body | contains("ERROR") or contains("WARNING")] == [true, true]' "${WORK}/plan.json"
  [ "$(data .summary.body | jq -r '.findings[].rule')" = r1 ]
  publish
  scans "$(scan Semgrep "$(finding r1 2 INFO)" "$(finding r2 2 WARNING)" "$(finding r3 2 ERROR)" "$(finding r4 3 ERROR)")"
  plan MAX_INLINE=2
  jq -e '.review == null' "${WORK}/plan.json"
  [ "$(data .summary.body | jq -c '[.findings[].rule]')" = '["r4","r1"]' ]
}

@test "Files that the base branch also changed get no inline comments" {
  echo '["app.py"]' > "${WORK}/shifted.json"
  scans "$(scan Semgrep "$(finding r1 2)")"
  plan
  jq -e '.review == null and (.summary.body | contains("app&#46;py&#58;2"))' "${WORK}/plan.json"
}

@test "Untrusted text cannot close the hidden comment, mention users, or add markup" {
  local message=$'a --> --!> <img src=x> @octocat [x](https://evil.example)\n| `code` ---'
  scans "$(scan Semgrep "$(finding 'r<!--1' 2 ERROR "${message}")" "$(finding r3 5 ERROR "${message}")")"
  plan
  local body
  for body in '.review.comments[0].body' .summary.body; do
    [ "$(jq -r "${body}" "${WORK}/plan.json" | grep -o -- '-->' | wc -l)" -eq 1 ]
    [ "$(jq -r "${body}" "${WORK}/plan.json" | grep -o '<!--' | wc -l)" -eq 1 ]
    run ! grep -Eq '[@`]|<img|\]\(' <<< "$(jq -r "${body} | split(\"<!--\")[0]" "${WORK}/plan.json")"
  done
  [ "$(data '.review.comments[0].body' | jq -r .message)" = "${message//$'\n'/ }" ]
}

@test "The summary comment stays below the GitHub size limit" {
  local long
  long="$(printf '<%.0s' {1..600})"
  scans "$(jq -nc --arg long "${long}" '{scanner: "Semgrep", commit: "merge", findings: [range(400) | {code: "c", rule: "r\(.)", severity: "ERROR", path: ($long + "/\(.)"), line: 1, message: $long}]}')"
  plan
  jq -e '.summary.body | length < 60000 and contains(" of 400.")' "${WORK}/plan.json"
}

@test "Outdated runs and missing results change nothing" {
  cat > "${BATS_TEST_TMPDIR}/bin/gh" << 'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${CALLS}"
echo newer
SH
  chmod +x "${BATS_TEST_TMPDIR}/bin/gh"
  step "Collect pull request state" SEMGREP_RESULTS= OPENGREP_RESULTS= SONARQUBE_RESULTS=
  [ "${status}" -eq 0 ]
  [[ "${output}" == '::notice::No scan completed with results'* ]]
  [ ! -s "${CALLS}" ]
  step "Collect pull request state" "SEMGREP_RESULTS=$(scan Semgrep)" OPENGREP_RESULTS= "SONARQUBE_RESULTS=$(scan SonarQube)"
  [ "${status}" -eq 0 ]
  jq -e 'map(.scanner) == ["Semgrep", "SonarQube"]' "${WORK}/scans.json"
  [[ "${output}" == '::notice::The pull request has a newer commit'* ]]
  [ "$(wc -l < "${CALLS}")" -eq 1 ]
  [ ! -s "${GITHUB_OUTPUT}" ]
}

@test "A read-only token skips the comments without failing, unlike other API errors" {
  cat > "${BATS_TEST_TMPDIR}/bin/gh" << 'SH'
#!/usr/bin/env bash
echo "gh: failed (HTTP ${HTTP_STATUS})" >&2
exit 1
SH
  chmod +x "${BATS_TEST_TMPDIR}/bin/gh"
  jq -n '{updates: [{id: 5, body: "u"}], review: null, summary: null}' > "${WORK}/plan.json"
  step "Apply comment changes" HTTP_STATUS=403
  [ "${status}" -eq 0 ]
  [[ "${output}" == '::warning::The token cannot write'* ]]
  step "Apply comment changes" HTTP_STATUS=422
  [ "${status}" -eq 1 ]
}

@test "Planned changes are sent to the matching GitHub endpoints" {
  cat > "${BATS_TEST_TMPDIR}/bin/gh" << 'SH'
#!/usr/bin/env bash
printf '%s %s\n' "$*" "$(jq -c .)" >> "${CALLS}"
SH
  chmod +x "${BATS_TEST_TMPDIR}/bin/gh"
  jq -n '{updates: [{id: 5, body: "u"}], review: {event: "COMMENT"}, summary: {id: null, body: "s"}}' > "${WORK}/plan.json"
  step "Apply comment changes"
  [ "${status}" -eq 0 ]
  diff "${CALLS}" - << 'CALLS'
api --silent --method PATCH repos/o/r/pulls/comments/5 --input - {"body":"u"}
api --silent --method POST repos/o/r/pulls/7/reviews --input - {"event":"COMMENT"}
api --silent --method POST repos/o/r/issues/7/comments --input - {"body":"s"}
CALLS
  : > "${CALLS}"
  jq -n '{updates: [], review: null, summary: {id: 9, body: "s"}}' > "${WORK}/plan.json"
  step "Apply comment changes"
  [ "$(cat "${CALLS}")" = 'api --silent --method PATCH repos/o/r/issues/comments/9 --input - {"body":"s"}' ]
}
