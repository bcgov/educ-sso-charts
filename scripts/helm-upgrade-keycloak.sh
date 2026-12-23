#!/usr/bin/env bash
# Upgrade the existing Helm release after a stopped-writer database backup.
set -euo pipefail
umask 077
namespace=${1:?Usage: helm-upgrade-keycloak.sh NAMESPACE IMAGE_DIGEST MAVEN_VERSION [URL]}
image=${2:?Digest-pinned ghcr.io/bcgov/soam image required}
version=${3:?Exact Keycloak version reported by the image required}
url=${4:-}
release=${HELM_RELEASE:-sso-keycloak}
export KEYCLOAK_DEPLOYMENT=${KEYCLOAK_DEPLOYMENT:-sso-keycloak}
root=$(cd "$(dirname "$0")/.." && pwd)
work=${UPGRADE_DIRECTORY:-$(mktemp -d)}
mkdir -p "$work"
export KEYCLOAK_LIVE="$work/live.yaml"
phase=preflight
operation='validate inputs and Helm version'
failure_log=
jq -n --arg namespace "$namespace" --arg release "$release" \
  '{namespace:$namespace,release:$release,status:"started",phase:"preflight"}' > "$work/record.json"
on_exit() {
  result=$?
  if [[ "$result" != 0 ]]; then
    # Only fixed categories are published: raw logs/manifests may contain secrets.
    category='command or validation failed'
    if [[ -n "$failure_log" && -f "$failure_log" ]]; then
      if grep -Eqi 'timed out|timeout|deadline exceeded' "$failure_log"; then category='timeout'
      elif grep -Eqi 'forbidden|unauthorized' "$failure_log"; then category='authorization denied'
      elif grep -Eqi 'not found|notfound' "$failure_log"; then category='resource not found'
      elif grep -Eqi 'post.render' "$failure_log"; then category='post-renderer failed'
      elif grep -Eqi 'invalid|validation' "$failure_log"; then category='validation failed'
      fi
    fi
    echo "Upgrade stopped: phase=$phase; operation=$operation; exit=$result; category=$category. Inspect the release before retrying." >&2
    jq --arg phase "$phase" --arg operation "$operation" --arg category "$category" --argjson code "$result" \
      '.status="failed" | .phase=$phase | .failure={operation:$operation,exit_code:$code,category:$category}' \
      "$work/record.json" > "$work/record.tmp"
    mv "$work/record.tmp" "$work/record.json"
  fi
}
trap on_exit EXIT
run_logged() {
  operation=$1
  failure_log="$work/$2"
  shift 2
  "$@" > "$failure_log" 2>&1
  failure_log=
}
[[ "$namespace" =~ ^[a-z0-9][a-z0-9-]*$ ]]
[[ "$image" =~ ^ghcr\.io/bcgov/soam@sha256:[a-f0-9]{64}$ ]]
[[ "$version" =~ ^26\.[0-9]+\.[0-9]+(\.redhat-[0-9]+)?$ ]]
case "$namespace" in
  75e61b-dev) canonical=https://soam-dev.apps.silver.devops.gov.bc.ca/auth ;;
  75e61b-test) canonical=https://soam-test.apps.silver.devops.gov.bc.ca/auth ;;
  75e61b-prod) canonical=https://soam-prod.apps.silver.devops.gov.bc.ca/auth ;;
  *) canonical=$url ;;
esac
url=${url%/}
url=${url:-$canonical}
[[ "$url" == "$canonical" && "$url" =~ ^https://[a-z0-9.-]+/auth$ ]]
[[ $(helm version --template '{{.Version}}') == v3.* ]]
backup=deployment/backup-sso-keycloak-backup-storage
operation='read and validate existing release'
helm get manifest "$release" -n "$namespace" > "$work/release.yaml"
previous_revision=$(helm history "$release" -n "$namespace" -o json | jq -er 'last.revision | tonumber')
# A release with no Deployment cannot safely be upgraded using this procedure.
[[ $(yq ea '[select(.kind == "Deployment" and .metadata.name == strenv(KEYCLOAK_DEPLOYMENT))] | length' "$work/release.yaml") == 1 ]]
capture_live() {
  oc -n "$namespace" get -f "$work/release.yaml" -o yaml > "$work/list.yaml"
  yq '(select(.kind == "List") | .items[] | split_doc), select(.kind != "List")' "$work/list.yaml" > "$KEYCLOAK_LIVE"
}
capture_live
replicas=$(yq 'select(.kind == "Deployment" and .metadata.name == strenv(KEYCLOAK_DEPLOYMENT)) | .spec.replicas' "$KEYCLOAK_LIVE")
[[ "$replicas" =~ ^[1-9][0-9]*$ ]]
old_image=$(yq 'select(.kind == "Deployment" and .metadata.name == strenv(KEYCLOAK_DEPLOYMENT)) |
  .spec.template.spec.containers[] | select(.name == "sso-keycloak") | .image' "$KEYCLOAK_LIVE")
db=$(yq 'select(.kind == "Deployment" and .metadata.name == strenv(KEYCLOAK_DEPLOYMENT)) |
  .spec.template.spec.containers[] | select(.name == "sso-keycloak") |
  .env[] | select(.name == "KC_DB_URL") | .value' "$KEYCLOAK_LIVE")
[[ "$db" == jdbc:postgresql://sso-patroni:5432/ssokeycloak ]]
autoscalers=$(oc -n "$namespace" get hpa -o json |
  jq --arg name "$KEYCLOAK_DEPLOYMENT" '[.items[] | select(.spec.scaleTargetRef.name == $name)] | length')
[[ "$autoscalers" == 0 ]]
oc -n "$namespace" rollout status "deployment/$KEYCLOAK_DEPLOYMENT" --timeout=60s
oc -n "$namespace" get "$backup" -o name >/dev/null
helm dependency build --skip-refresh "$root/charts/keycloak"
mkdir -p "$work/chart"
helm package "$root/charts/keycloak" --app-version "$version" --destination "$work/chart"
chart=$(find "$work/chart" -maxdepth 1 -name 'sso-keycloak-*.tgz')
[[ -n "$chart" && "$chart" != *$'\n'* ]]

# The selected image version flows into Helm labels and release values.
args=("$release" "$chart" -n "$namespace" --reuse-values --no-hooks
  -f "$root/charts/keycloak/values-upgrade.yaml"
  --set-string "image.reference=$image"
  --set-string "keycloak.version=$version"
  --set-string "keycloak.hostname=$url"
  --post-renderer "$root/scripts/helm-preserve-keycloak-resources.sh"
  --timeout 15m)
# Validate rendering and release ownership before the maintenance window.
run_logged 'Helm server dry-run' preview.log helm upgrade "${args[@]}" --set replicaCount=1 --dry-run=server
jq -n --arg namespace "$namespace" --arg release "$release" --arg old "$old_image" \
  --arg new "$image" --arg version "$version" --argjson replicas "$replicas" \
  --argjson revision "$previous_revision" \
  '{namespace:$namespace,release:$release,previous_image:$old,new_image:$new,
    previous_helm_revision:$revision,keycloak_version:$version,replicas:$replicas,status:"started"}' > "$work/record.json"
phase=stop
operation='stop Keycloak and confirm all pods deleted'
echo "Stopping $namespace/$KEYCLOAK_DEPLOYMENT (original replicas: $replicas)"
oc -n "$namespace" scale "deployment/$KEYCLOAK_DEPLOYMENT" --current-replicas="$replicas" --replicas=0
selector=$(oc -n "$namespace" get deploy "$KEYCLOAK_DEPLOYMENT" -o json |
  jq -r '.spec.selector.matchLabels | to_entries | map(.key+"="+.value) | join(",")')
pods=$(oc -n "$namespace" get pods -l "$selector" -o name)
if [[ -n "$pods" ]]; then
  oc -n "$namespace" wait --for=delete pods -l "$selector" --timeout=180s
fi
pods=$(oc -n "$namespace" get pods -l "$selector" -o name)
[[ -z "$pods" ]]
phase=backup
operation='list existing backup archives'
# No restore is performed. Archive checks run only against the backup PVC.
list_archives() {
  oc -n "$namespace" exec "$backup" -c backup-storage -- \
    find /backups -type f -name 'sso-patroni-ssokeycloak_*.sql.gz' \
      '(' -path '/backups/daily/*' -o -path '/backups/weekly/*' -o -path '/backups/monthly/*' ')'
}
list_archives | LC_ALL=C sort > "$work/before"
run_logged 'create database backup' backup.log \
  oc -n "$namespace" exec "$backup" -c backup-storage -- sh -ec \
  'if pgrep -x pg_dump >/dev/null; then exit 1; fi; exec /backup.sh -1'
operation='locate and validate new backup archive'
list_archives | LC_ALL=C sort > "$work/after"
dump=$(LC_ALL=C comm -13 "$work/before" "$work/after")
[[ "$dump" =~ ^/backups/(daily|weekly|monthly)/[0-9-]+/sso-patroni-ssokeycloak_[0-9_-]+\.sql\.gz$ ]]
oc -n "$namespace" exec "$backup" -c backup-storage -- gzip -t "$dump"
oc -n "$namespace" exec "$backup" -c backup-storage -- sh -ec \
  'gzip -cd "$1" | tail -n 15 | grep -q "^-- PostgreSQL database dump complete"' sh "$dump"
jq --arg dump "$dump" '.backup=$dump | .status="backed-up"' "$work/record.json" > "$work/record.tmp"
mv "$work/record.tmp" "$work/record.json"
echo "Rollback backup: $dump"

phase=migration
operation='capture live resources before migration'
capture_live
run_logged 'Helm upgrade to one replica' helm-first.log helm upgrade "${args[@]}" --set replicaCount=1 --wait
operation='verify migrated server OIDC discovery'
curl -fsS --max-time 20 "$url/realms/master/.well-known/openid-configuration" |
  jq -e --arg issuer "$url/realms/master" '.issuer == $issuer' >/dev/null
phase=replicas
operation='capture live resources before replica restoration'
capture_live
run_logged 'Helm restore replica count' helm-final.log helm upgrade "${args[@]}" --set replicaCount="$replicas" --wait
operation='verify restored replicas OIDC discovery'
curl -fsS --max-time 20 "$url/realms/master/.well-known/openid-configuration" |
  jq -e --arg issuer "$url/realms/master" '.issuer == $issuer' >/dev/null
jq '.status="complete"' "$work/record.json" > "$work/record.tmp"
mv "$work/record.tmp" "$work/record.json"
echo "Helm upgrade complete: $replicas replicas available. Test brokered login next."
