#!/usr/bin/env bash
# Offline regression checks using Helm's actual post-renderer interface.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
[[ $(helm version --template '{{.Version}}') == v3.* ]]
helm dependency build --skip-refresh "$root/charts/keycloak" >/dev/null
image=ghcr.io/bcgov/soam@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
common=(sso-keycloak "$root/charts/keycloak" --namespace upgrade-test --no-hooks
  -f "$root/charts/keycloak/values-upgrade.yaml"
  --set-string image.reference=ghcr.io/bcgov/soam@sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
  --set keycloak.version=26.6.10.redhat-00001
  --set keycloak.hostname=https://soam-upgrade-test.example/auth)
helm template "${common[@]}" --set replicaCount=3 > "$work/old.yaml"
# Custom lists replace Helm defaults: management settings must survive independently.
cat > "$work/custom-env.yaml" <<'YAML'
extraEnvs:
  - name: CUSTOM_SOAM_SETTING
    value: retain-custom
  - name: KC_HTTP_MANAGEMENT_PORT
    value: "8443"
  - name: KC_HOSTNAME
    value: https://stale-host.example/auth
YAML
helm template "${common[@]}" -f "$work/custom-env.yaml" > "$work/custom.yaml"
yq -o=json 'select(.kind=="Deployment") | .spec.template.spec.containers[0]' "$work/custom.yaml" |
  jq -e '
    .livenessProbe.httpGet.port==9000 and .readinessProbe.httpGet.port==9000 and
    ([.env[]|select(.name=="KC_HTTP_MANAGEMENT_RELATIVE_PATH")]|length==1 and .[0].value=="/") and
    ([.env[]|select(.name=="KC_HTTP_MANAGEMENT_SCHEME")]|length==1 and .[0].value=="http") and
    ([.env[]|select(.name=="KC_HTTP_MANAGEMENT_PORT")]|length==1 and .[0].value=="9000") and
    any(.env[];.name=="CUSTOM_SOAM_SETTING" and .value=="retain-custom") and
    ([.env[]|select(.name=="KC_HOSTNAME")]|length==1 and .[0].value=="https://soam-upgrade-test.example/auth")' >/dev/null
# Preserve literal/source fallbacks only when no explicit chart hostname is selected.
for source in literal valueFrom; do
  if [[ "$source" == valueFrom ]]; then
    yq '(.extraEnvs[] | select(.name=="KC_HOSTNAME")) =
      {"name":"KC_HOSTNAME","valueFrom":{"configMapKeyRef":{"name":"legacy-hostname","key":"url"}}}' \
      "$work/custom-env.yaml" > "$work/source-env.yaml"
  else
    cp "$work/custom-env.yaml" "$work/source-env.yaml"
  fi
  helm template "${common[@]}" -f "$work/source-env.yaml" > "$work/hostname-selected.yaml"
  yq -o=json 'select(.kind=="Deployment") | .spec.template.spec.containers[0].env' "$work/hostname-selected.yaml" |
    jq -e '[.[]|select(.name=="KC_HOSTNAME")]|length==1 and
      .[0].value=="https://soam-upgrade-test.example/auth" and (.[0]|has("valueFrom")|not)' >/dev/null
  helm template "${common[@]}" -f "$work/source-env.yaml" --set-string keycloak.hostname= > "$work/hostname-fallback.yaml"
  yq -o=json 'select(.kind=="Deployment") | .spec.template.spec.containers[0].env' "$work/hostname-fallback.yaml" |
    jq -e --arg source "$source" '[.[]|select(.name=="KC_HOSTNAME")]|length==1 and
      (if $source=="literal" then .[0].value=="https://stale-host.example/auth"
       else .[0].valueFrom.configMapKeyRef.name=="legacy-hostname" end)' >/dev/null
done
# Simulate live changes that would otherwise be lost by rendering stale release values.
yq '
  (select(.kind == "StatefulSet").spec.replicas) = 5 |
  (select(.kind == "StatefulSet").spec.template.spec.containers[0].image) = "preserve-this-patroni-image" |
  (select(.kind == "Deployment").spec.template.spec.containers[0].env) +=
    [{"name":"MANUAL_SOAM_SETTING","value":"retain-this-setting"},
     {"name":"MANUAL_SECRET","valueFrom":{"secretKeyRef":{"name":"existing-secret","key":"password"}}}] |
  (select(.kind == "Deployment").spec.template.spec.containers[0].env[] | select(.name == "KC_HOSTNAME")) =
    {"name":"KC_HOSTNAME","valueFrom":{"configMapKeyRef":{"name":"old-hostname","key":"url"}}} |
  (select(.kind == "Deployment").spec.template.spec.containers[0].livenessProbe) =
    {"exec":{"command":["old-probe"]},"initialDelaySeconds":240} |
  .metadata.resourceVersion = "123" |
  .metadata.uid = "synthetic-uid" |
  .status = {"synthetic":"ignore"}
' "$work/old.yaml" > "$work/live.yaml"
cat >> "$work/live.yaml" <<'YAML'
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: legacy-resource-still-owned-by-release
data:
  keep: this
YAML
export KEYCLOAK_LIVE="$work/live.yaml"
helm template "${common[@]}" -f "$work/source-env.yaml" \
  --post-renderer "$root/scripts/helm-preserve-keycloak-resources.sh" > "$work/hostname-upgrade.yaml"
yq -o=json 'select(.kind=="Deployment") | .spec.template.spec.containers[0].env' "$work/hostname-upgrade.yaml" |
  jq -e '[.[]|select(.name=="KC_HOSTNAME")]|length==1 and
    .[0].value=="https://soam-upgrade-test.example/auth" and .[0].valueFrom==null' >/dev/null
helm template "${common[@]}" --set replicaCount=1 --set-string "image.reference=$image" \
  --set keycloak.version=26.6.11.redhat-00001 \
  --post-renderer "$root/scripts/helm-preserve-keycloak-resources.sh" > "$work/upgraded.yaml"

normalize='del(.status, .metadata.resourceVersion, .metadata.uid, .metadata.creationTimestamp,
  .metadata.managedFields, .metadata.generation)'
for which in live upgraded; do
  yq -o=json -I=0 "select(.kind != \"Deployment\") | $normalize" "$work/$which.yaml" |
    jq -sS 'sort_by(.kind,.metadata.name)' > "$work/$which-db.json"
done
cmp "$work/live-db.json" "$work/upgraded-db.json"

export EXPECTED_IMAGE="$image"
yq -o=json 'select(.kind=="Deployment")' "$work/upgraded.yaml" |
  jq -e --arg image "$image" '
    .spec.replicas==1 and
    .metadata.labels["app.kubernetes.io/version"]=="26.6.11.redhat-00001" and
    (.spec.template.spec.containers[0] |
      .image==$image and
      .livenessProbe.httpGet=={"path":"/health/live","port":9000,"scheme":"HTTP"} and
      ([.livenessProbe,.readinessProbe] | all(.[];
        has("exec") and .exec==null and has("tcpSocket") and .tcpSocket==null and has("grpc") and .grpc==null)) and
      .readinessProbe.httpGet.port==9000 and
      any(.env[]; .name=="MANUAL_SOAM_SETTING" and .value=="retain-this-setting") and
      any(.env[]; .name=="MANUAL_SECRET" and .valueFrom.secretKeyRef.name=="existing-secret") and
      any(.env[]; .name=="KC_HOSTNAME" and .value=="https://soam-upgrade-test.example/auth" and
        has("valueFrom") and .valueFrom==null))
  ' >/dev/null

# Everything outside the explicitly chart-controlled upgrade fields is identical.
for which in live upgraded; do
  yq -o=json 'select(.kind=="Deployment")' "$work/$which.yaml" |
    jq -S 'del(.status,.metadata.resourceVersion,.metadata.uid,.metadata.generation,
      .metadata.creationTimestamp,.metadata.managedFields,
      .metadata.labels["app.kubernetes.io/version"],.spec.replicas,
      .spec.template.metadata.labels["app.kubernetes.io/version"],
      .spec.template.spec.containers[0].image,
      .spec.template.spec.containers[0].livenessProbe,
      .spec.template.spec.containers[0].readinessProbe) |
      .spec.template.spec.containers[0].env |= map(select(.name | test("^KC_(HOSTNAME|HTTP_MANAGEMENT_(RELATIVE_PATH|SCHEME|PORT))$") | not))' \
      > "$work/$which-app.json"
done
cmp "$work/live-app.json" "$work/upgraded-app.json"

# The second Helm upgrade restores the original count without changing the database resources.
export KEYCLOAK_LIVE="$work/upgraded.yaml"
helm template "${common[@]}" --set replicaCount=3 --set-string "image.reference=$image" \
  --set keycloak.version=26.6.11.redhat-00001 \
  --post-renderer "$root/scripts/helm-preserve-keycloak-resources.sh" > "$work/final.yaml"
[[ $(yq 'select(.kind=="Deployment") | .spec.replicas' "$work/final.yaml") == 3 ]]
yq -o=json -I=0 "select(.kind != \"Deployment\") | $normalize" "$work/final.yaml" |
  jq -sS 'sort_by(.kind,.metadata.name)' > "$work/final-db.json"
cmp "$work/live-db.json" "$work/final-db.json"
mkdir "$work/packages"
helm package "$root/charts/keycloak" --app-version 26.6.11.redhat-00001 \
  --destination "$work/packages" >/dev/null
chart_version=$(yq '.version' "$root/charts/keycloak/Chart.yaml")
[[ $(helm show chart "$work/packages/sso-keycloak-$chart_version.tgz" | yq '.appVersion') == 26.6.11.redhat-00001 ]]

# Unspecified versions/images must fail rather than silently deploy an old default.
if helm template sso-keycloak "$root/charts/keycloak" \
  --set keycloak.version=26.6.11.redhat-00001 > "$work/missing-image.log" 2>&1; then
  echo 'Missing image was incorrectly accepted' >&2
  exit 1
fi
grep -q 'Set image.reference or image.tag' "$work/missing-image.log"
if helm template sso-keycloak "$root/charts/keycloak" \
  --set-string "image.reference=$image" > "$work/missing-version.log" 2>&1; then
  echo 'Missing server version was incorrectly accepted' >&2
  exit 1
fi
grep -q 'Set keycloak.version' "$work/missing-version.log"

# Helm cannot use a release without the target Deployment to adopt unrelated resources.
yq 'select(.kind!="Deployment")' "$work/live.yaml" > "$work/missing.yaml"
if KEYCLOAK_LIVE="$work/missing.yaml" helm template "${common[@]}" \
  --post-renderer "$root/scripts/helm-preserve-keycloak-resources.sh" > "$work/error.log" 2>&1; then
  echo 'Missing Deployment was incorrectly accepted' >&2
  exit 1
fi
echo 'Passed: Helm rendering, Patroni/resource preservation, SOAM settings, probes, replica restoration, appVersion packaging, and missing-release guard.'
