#!/usr/bin/env bash
# Helm 3 post-renderer: retain the live release inventory and upgrade only Keycloak.
set -euo pipefail
: "${KEYCLOAK_LIVE:?Path to private live-resource snapshot is required}"
: "${KEYCLOAK_DEPLOYMENT:=sso-keycloak}"
export KEYCLOAK_DEPLOYMENT
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cat > "$work/rendered.yaml"
for file in "$work/rendered.yaml" "$KEYCLOAK_LIVE"; do
  count=$(yq ea '[select(.kind == "Deployment" and .metadata.name == strenv(KEYCLOAK_DEPLOYMENT))] | length' "$file")
  if [[ "$count" != 1 ]]; then
    echo "Expected exactly one Keycloak Deployment in both the chart and existing release" >&2
    exit 1
  fi
done
export KEYCLOAK_CANDIDATE="$work/deployment.yaml"
yq 'select(.kind == "Deployment" and .metadata.name == strenv(KEYCLOAK_DEPLOYMENT))' \
  "$work/rendered.yaml" > "$KEYCLOAK_CANDIDATE"
# A renamed container needs an explicit migration, not an accidental second container.
for file in "$KEYCLOAK_CANDIDATE" "$KEYCLOAK_LIVE"; do
  count=$(yq ea '[select(.kind == "Deployment" and .metadata.name == strenv(KEYCLOAK_DEPLOYMENT)) |
    .spec.template.spec.containers[] | select(.name == "sso-keycloak")] | length' "$file")
  [[ "$count" == 1 ]]
done

# Explicit nulls remove live-only handlers/valueFrom during Helm three-way merge.
yq '
  load(strenv(KEYCLOAK_CANDIDATE)) as $desired |
  ($desired.spec.template.spec.containers[] | select(.name == "sso-keycloak")) as $container |
  del(.status, .metadata.managedFields, .metadata.resourceVersion, .metadata.uid,
      .metadata.creationTimestamp, .metadata.generation) |
  (
    select(.kind == "Deployment" and .metadata.name == strenv(KEYCLOAK_DEPLOYMENT)) |
    .spec.replicas = $desired.spec.replicas |
    .metadata.labels."app.kubernetes.io/version" = $desired.metadata.labels."app.kubernetes.io/version" |
    .spec.template.metadata.labels."app.kubernetes.io/version" = $desired.spec.template.metadata.labels."app.kubernetes.io/version" |
    (.spec.template.spec.containers[] | select(.name == "sso-keycloak")) |= (
      .image = $container.image |
      .livenessProbe = ({"exec": null, "tcpSocket": null, "grpc": null, "httpGet": null} * $container.livenessProbe) |
      .readinessProbe = ({"exec": null, "tcpSocket": null, "grpc": null, "httpGet": null} * $container.readinessProbe) |
      .env = (
        ((.env // []) | map(select(.name | test("^KC_(HOSTNAME|HTTP_MANAGEMENT_(RELATIVE_PATH|SCHEME|PORT))$") | not))) +
        (($container.env // []) | map(select(.name | test("^KC_(HOSTNAME|HTTP_MANAGEMENT_(RELATIVE_PATH|SCHEME|PORT))$"))))
      ) |
      (.env[] | select(.name | test("^KC_(HOSTNAME|HTTP_MANAGEMENT_(RELATIVE_PATH|SCHEME|PORT))$"))).valueFrom = null
    )
  ),
  select(.kind != "Deployment" or .metadata.name != strenv(KEYCLOAK_DEPLOYMENT))
' "$KEYCLOAK_LIVE"
