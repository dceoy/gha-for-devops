#!/usr/bin/env bats
#
# Run the action's pull request report step with the pinned reviewdog against a local GitHub API that keeps the comments.

bats_require_minimum_version 1.5.0

setup() {
  ACTION="${BATS_TEST_DIRNAME}/../action.yml"
  REPORT="${BATS_TEST_TMPDIR}/report.sarif"
  COMMENTS="${BATS_TEST_TMPDIR}/comments.json"
  TOOL="aqua:reviewdog/reviewdog@$(yq -r '.runs.steps[] | select(.name == "Check inputs") | .env.REVIEWDOG_VERSION' "${ACTION}")"
  mise --no-config x "${TOOL}" -- reviewdog -version > /dev/null 2>&1 || skip "mise cannot provide reviewdog"
  yq -r '.runs.steps[] | select(.name == "Report as pull request review comments") | .run' "${ACTION}" > "${BATS_TEST_TMPDIR}/step.sh"
  git init --quiet "${BATS_TEST_TMPDIR}/repo"
  cd "${BATS_TEST_TMPDIR}/repo" || return
  echo '{"pull_request": {"number": 1, "head": {"sha": "abc"}}, "repository": {"name": "r", "owner": {"login": "o"}}}' > "${BATS_TEST_TMPDIR}/event.json"
  node - "${COMMENTS}" "${BATS_TEST_TMPDIR}/port" 3>&- << 'JS' &
const { renameSync, writeFileSync } = require('node:fs');
const [comments, port] = process.argv.slice(2);
const diff = 'diff --git a/a.py b/a.py\nnew file mode 100644\n--- /dev/null\n+++ b/a.py\n@@ -0,0 +1 @@\n+run(cmd)\n';
let posted = [];
let id = 0;
const save = () => writeFileSync(comments, JSON.stringify(posted));
save();
const server = require('node:http').createServer(async (request, response) => {
  let body = '';
  for await (const chunk of request) body += chunk;
  const route = `${request.method} ${request.url.split('?')[0]}`;
  let reply = {};
  if (route === 'GET /repos/o/r/pulls/1') reply = diff;
  else if (route === 'GET /repos/o/r/pulls/1/comments') reply = posted;
  else if (route === 'GET /repos/o/r') reply = { html_url: 'https://github.com/o/r' };
  else if (route === 'POST /repos/o/r/pulls/1/reviews') posted.push(...JSON.parse(body).comments.map(comment => ({ ...comment, id: ++id })));
  else if (route.startsWith('DELETE /repos/o/r/pulls/comments/')) posted = posted.filter(comment => comment.id !== Number(route.split('/').pop()));
  else response.statusCode = 500;
  save();
  response.end(typeof reply === 'string' ? reply : JSON.stringify(reply));
}).listen(0, '127.0.0.1', () => {
  writeFileSync(`${port}.tmp`, String(server.address().port));
  renameSync(`${port}.tmp`, port);
});
JS
  SERVER=$!
  for _ in {1..100}; do
    [[ ! -e "${BATS_TEST_TMPDIR}/port" ]] || return 0
    sleep 0.1
  done
  return 1
}

teardown() {
  [[ -z "${SERVER:-}" ]] || kill "${SERVER}"
}

# Report the given number of findings (0 or 1) as the scan with the given name.
report() {
  jq -n --argjson findings "$2" '{version: "2.1.0", runs: [{tool: {driver: {name: "Scanner"}}, results: [range($findings) | {
    ruleId: "r", level: "error", message: {text: "ERROR: m"}, partialFingerprints: {primaryLocationLineHash: "0:1"},
    locations: [{physicalLocation: {artifactLocation: {uri: "a.py"}, region: {startLine: 1}}}]}]}]}' > "${REPORT}"
  env GITHUB_ACTIONS=true "GITHUB_EVENT_PATH=${BATS_TEST_TMPDIR}/event.json" "GITHUB_API=http://127.0.0.1:$(cat "${BATS_TEST_TMPDIR}/port")/" \
    REVIEWDOG_GITHUB_API_TOKEN=unused "TOOL=${TOOL}" "NAME=$1" "REPORT=${REPORT}" bash --noprofile --norc -eo pipefail "${BATS_TEST_TMPDIR}/step.sh"
}

comment_ids() {
  jq -c 'map(.id)' "${COMMENTS}"
}

@test "A finding that two scans share keeps a comment until neither scan reports it" {
  report 'semgrep / api' 1
  report 'semgrep / web' 1
  [ "$(comment_ids)" = '[1,2]' ]
  report 'semgrep / api' 0
  [ "$(comment_ids)" = '[2]' ]
  report 'semgrep / web' 0
  [ "$(comment_ids)" = '[]' ]
}

@test "A scan does not repeat its own comment" {
  report 'semgrep / api' 1
  report 'semgrep / api' 1
  [ "$(comment_ids)" = '[1]' ]
}
