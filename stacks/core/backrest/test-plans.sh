#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"

render() {
  docker run --rm -i --network none -e VPS_USER=sphoono --entrypoint yq \
    -v "$PWD:/core:ro" mikefarah/yq:4.55.1 \
    -p yaml -o json --from-file /core/plans.yq -
}

render <<<'{}' | jq -e '.plans == [] and .instance == "sphoono" and .auth.users[0].name == "sphoono"' >/dev/null
render <<<'example: {volume: app_data}' | jq -e \
  '.plans[0] | .paths == ["/var/lib/docker/volumes/app_data/_data"] and .hooks == [] and .excludes == []' >/dev/null
render <<<'example: {volume: app_data, pause: [app-1], exclude: [logs]}' | jq -e \
  '.plans[0] | .hooks[0].actionDocker.containers == ["app-1"] and .hooks[1].actionDocker.action == "ACTION_UNPAUSE" and .excludes == ["/var/lib/docker/volumes/app_data/_data/logs"]' >/dev/null

for invalid in '[]' 'false' 'example: {}' 'example: {volume: 123}' \
  'example: {volume: ../other}' 'example: {volume: app_data, typo: true}' \
  'example: {volume: app_data, pause: app-1}' \
  'example: {volume: app_data, exclude: [123]}'; do
  if render <<<"$invalid" >/dev/null; then
    echo "Unexpectedly accepted: $invalid" >&2
    exit 1
  fi
done
