#!/usr/bin/env bash
# Confirm the selected Red Hat container, then discover the exact Maven version.
set -euo pipefail
image=${1:?Usage: keycloak-build.sh REDHAT_IMAGE EXPECTED_VERSION}
expected=${2:?Expected server version, e.g. 26.6.10}
[[ "$image" =~ ^registry\.redhat\.io/rhbk/keycloak-rhel9(:[a-zA-Z0-9_.-]+|@sha256:[a-f0-9]{64})$ ]]
[[ "$expected" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
docker pull --platform linux/amd64 "$image"
base=$(docker image inspect "$image" --format '{{index .RepoDigests 0}}')
[[ "$base" =~ ^registry\.redhat\.io/rhbk/keycloak-rhel9@sha256:[a-f0-9]{64}$ ]]
version=$(docker run --rm --platform linux/amd64 "$base" --version |
  sed -n 's/^Keycloak //p')
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+(\.redhat-[0-9]+)?$ ]]
if [[ "${version%%.redhat-*}" != "$expected" ]]; then
  echo "Base image reports $version, expected $expected" >&2
  exit 1
fi
jar=$(docker run --rm --platform linux/amd64 --entrypoint /bin/sh "$base" -c \
  'find /opt/keycloak/lib -name "org.keycloak.keycloak-services-*.jar" -type f')
[[ "${jar##*/}" == "org.keycloak.keycloak-services-$version.jar" ]]
[[ "$jar" != *$'\n'* ]]
echo "Verified server and Maven version: $version"
if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
  printf 'base_image=%s\nmaven_version=%s\n' "$base" "$version" >> "$GITHUB_OUTPUT"
fi
