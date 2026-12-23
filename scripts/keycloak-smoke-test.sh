#!/usr/bin/env bash
# Exercise a real HTTP request: readiness alone did not detect the Netty conflict.
set -euo pipefail
image=${1:?Usage: keycloak-smoke-test.sh IMAGE}
container="soam-smoke-$$"
cleanup() {
  docker rm -f "$container" >/dev/null 2>&1 || true
}
trap cleanup EXIT

docker run -d --platform linux/amd64 --name "$container" -p 127.0.0.1::8080 -p 127.0.0.1::9000 \
  -e KC_DB=dev-file -e KC_CACHE=local -e KC_LOG=console \
  -e KC_HTTP_MANAGEMENT_RELATIVE_PATH=/ -e KC_HTTP_MANAGEMENT_SCHEME=http \
  -e KC_HOSTNAME=http://localhost:8080/auth \
  "$image" start-dev >/dev/null
http_port=$(docker port "$container" 8080/tcp | awk -F: '{print $NF}')
health_port=$(docker port "$container" 9000/tcp | awk -F: '{print $NF}')
ready=false
for attempt in $(seq 1 90); do
  if curl -fsS --max-time 5 "http://127.0.0.1:$health_port/health/ready" >/dev/null 2>&1; then
    ready=true
    break
  fi
  if [[ $(docker inspect "$container" --format '{{.State.Running}}') != true ]]; then
    break
  fi
  sleep 2
done
if [[ "$ready" != true ]]; then
  docker logs "$container"
  exit 1
fi
curl -fsS --max-time 10 "http://127.0.0.1:$http_port/auth/realms/master/.well-known/openid-configuration" |
  python3 -c 'import json, sys; d=json.load(sys.stdin); assert d["issuer"] == "http://localhost:8080/auth/realms/master"'
curl -fsS --max-time 10 "http://127.0.0.1:$http_port/auth/admin/master/console/" >/dev/null
echo 'Health, OIDC discovery and admin console passed. Brokered login still needs an environment test.'
