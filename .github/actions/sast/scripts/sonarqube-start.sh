#!/usr/bin/env bash
#
# Start a temporary SonarQube Community Build server that only this runner can reach.

set -euo pipefail

inclusions=
while IFS= read -r pattern; do
  if [[ -z "${pattern}" ]]; then
    continue
  fi
  if [[ ! "${pattern}" =~ ^[[:alnum:]_.*?/-]+$ ]]; then
    echo "::error::includes contains characters that SonarQube does not support."
    exit 1
  fi
  inclusions+="${inclusions:+,}**/${pattern}"
done <<< "${INCLUDES}"

if ! docker info > /dev/null 2>&1; then
  echo "::error::The sonarqube scanner requires a runner with Docker."
  exit 1
fi
container="$(docker run --detach --publish 127.0.0.1::9000 \
  --env SONAR_ES_BOOTSTRAP_CHECKS_DISABLE=true --env SONAR_TELEMETRY_ENABLE=false "${SONARQUBE_IMAGE}")"
echo "container=${container}" >> "${GITHUB_OUTPUT}"
url="http://$(docker port "${container}" 9000/tcp)"
deadline=$((SECONDS + 300))
until [[ "$(curl --silent --max-time 10 --noproxy '*' "${url}/api/system/status" | jq -r .status 2> /dev/null)" == UP ]]; do
  if ((SECONDS >= deadline)) || [[ "$(docker inspect --format '{{.State.Running}}' "${container}")" != true ]]; then
    docker logs --tail 50 "${container}"
    echo "::error::The temporary SonarQube server did not start."
    exit 1
  fi
  sleep 2
done

password="Aa1!$(openssl rand -hex 16)"
echo "::add-mask::${password}"
printf '%s' "${password}" | curl --silent --show-error --fail --noproxy '*' --user admin:admin \
  --data login=admin --data previousPassword=admin --data-urlencode password@- "${url}/api/users/change_password"
token="$(printf 'user = "admin:%s"' "${password}" | curl --silent --show-error --fail --noproxy '*' --config - \
  --data name=scan "${url}/api/user_tokens/generate" | jq -er .token)"
echo "::add-mask::${token}"
{
  echo "url=${url}"
  echo "token=${token}"
  echo "args=${inclusions:+-Dsonar.inclusions=${inclusions} }-Dsonar.qualitygate.wait=false -Dsonar.host.url=${url} -Dsonar.projectKey=local-scan"
} >> "${GITHUB_OUTPUT}"
