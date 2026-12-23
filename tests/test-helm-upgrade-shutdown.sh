#!/usr/bin/env bash
# Exercise the real upgrade script with offline OpenShift/Helm substitutes.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir "$work/bin"
export TEST_FIXTURE="$work/deployment.yaml"
cat > "$TEST_FIXTURE" <<'YAML'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: sso-keycloak
spec:
  replicas: 2
  selector:
    matchLabels:
      app: sso-keycloak
  template:
    spec:
      containers:
        - name: sso-keycloak
          image: previous-image
          env:
            - name: KC_DB_URL
              value: jdbc:postgresql://sso-patroni:5432/ssokeycloak
YAML
cat > "$work/bin/helm" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
case "$1" in
  version) echo v3.18.6 ;;
  get) cat "$TEST_FIXTURE" ;;
  history) echo '[{"revision":1}]' ;;
  dependency) exit 0 ;;
  package)
    while [[ "$1" != --destination ]]; do shift; done
    touch "$2/sso-keycloak-0.0.2.tgz"
    ;;
  upgrade)
    if [[ "$TEST_MODE" == preflight ]]; then
      echo 'Forbidden: synthetic-secret-do-not-publish' >&2
      exit 9
    fi
    if [[ " $* " != *' --dry-run=server '* ]]; then
      echo MIGRATION_REACHED >> "$TEST_TRACE"
      echo 'timed out: synthetic-secret-do-not-publish' >&2
      exit 42
    fi
    ;;
  *) exit 90 ;;
esac
SH
cat > "$work/bin/oc" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
[[ "$1" == -n ]]
shift 2
case "$1 $2" in
  'get -f')
    # oc returns a List for multiple resources, not separate YAML documents.
    yq -o=json '{"apiVersion":"v1","kind":"List","items":[.,
      {"apiVersion":"v1","kind":"Service","metadata":{"name":"sso-patroni"}}]}' "$TEST_FIXTURE"
    ;;
  'get hpa') echo '{"items":[]}' ;;
  'get deployment/backup-sso-keycloak-backup-storage') echo deployment/backup-sso-keycloak-backup-storage ;;
  'get deploy') echo '{"spec":{"selector":{"matchLabels":{"app":"sso-keycloak"}}}}' ;;
  'get pods')
    count=$(cat "$TEST_POD_COUNT")
    count=$((count + 1))
    echo "$count" > "$TEST_POD_COUNT"
    if [[ "$count" == "$TEST_FAIL_CALL" ]]; then
      echo 'Simulated API failure' >&2
      exit 7
    fi
    if [[ "$TEST_FAIL_CALL" == 2 && "$count" == 1 ]]; then echo pod/old; fi
    ;;
  'rollout status'|'scale deployment/sso-keycloak') exit 0 ;;
  'wait --for=delete') echo WAIT_REACHED >> "$TEST_TRACE" ;;
  'exec deployment/backup-sso-keycloak-backup-storage')
    echo BACKUP_REACHED >> "$TEST_TRACE"
    if [[ "$TEST_MODE" == archive ]]; then
      shift 5
      case "$1" in
        find)
          [[ " $* " == *' /backups/weekly/* '* && " $* " == *' /backups/monthly/* '* ]]
          if [[ -f "$TEST_POD_COUNT.backup" ]]; then printf '%s\n' "$TEST_DUMP"; fi
          ;;
        sh)
          if [[ "$*" == *'/backup.sh -1'* ]]; then
            touch "$TEST_POD_COUNT.backup"
          else
            [[ "${!#}" == "$TEST_DUMP" ]]
            echo FOOTER_CHECKED >> "$TEST_TRACE"
          fi
          ;;
        gzip)
          [[ "$2" == -t && "$3" == "$TEST_DUMP" ]]
          echo GZIP_CHECKED >> "$TEST_TRACE"
          ;;
        *) exit 90 ;;
      esac
      exit 0
    fi
    exit 42
    ;;
  *) echo "Unexpected fake oc invocation: $*" >&2; exit 90 ;;
esac
SH
chmod +x "$work/bin/helm" "$work/bin/oc"
export PATH="$work/bin:$PATH"
image=ghcr.io/bcgov/soam@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
export TEST_MODE=shutdown
for fail_call in 1 2 0; do
  case_dir="$work/case-$fail_call"
  mkdir "$case_dir"
  export TEST_FAIL_CALL="$fail_call" TEST_TRACE="$case_dir/trace" TEST_POD_COUNT="$case_dir/count"
  : > "$TEST_TRACE"
  echo 0 > "$TEST_POD_COUNT"
  if UPGRADE_DIRECTORY="$case_dir" bash "$root/scripts/helm-upgrade-keycloak.sh" \
    75e61b-test "$image" 26.6.10.redhat-00001 > "$case_dir/output" 2>&1; then
    echo 'Expected the injected failure to stop the upgrade' >&2
    exit 1
  fi
  if [[ "$fail_call" == 0 ]]; then
    grep -q BACKUP_REACHED "$TEST_TRACE"
    jq -e '.status=="failed" and .phase=="backup"' "$case_dir/record.json" >/dev/null
  else
    if grep -q BACKUP_REACHED "$TEST_TRACE"; then
      echo 'Backup was reached after a pod-list failure' >&2
      exit 1
    fi
    grep -q 'Simulated API failure' "$case_dir/output"
    jq -e '.status=="failed" and .phase=="stop"' "$case_dir/record.json" >/dev/null
    [[ $(cat "$TEST_POD_COUNT") == "$fail_call" ]]
    if [[ "$fail_call" == 2 ]]; then grep -q WAIT_REACHED "$TEST_TRACE"; fi
  fi
  if grep -q MIGRATION_REACHED "$TEST_TRACE"; then
    echo 'Migration was reached after an injected failure' >&2
    exit 1
  fi
done
for retention in daily weekly monthly; do
  case_dir="$work/$retention"
  mkdir "$case_dir"
  export TEST_MODE=archive TEST_FAIL_CALL=0 TEST_TRACE="$case_dir/trace" TEST_POD_COUNT="$case_dir/count"
  export TEST_DUMP="/backups/$retention/2026-12-23/sso-patroni-ssokeycloak_2026-12-23_20-00-00.sql.gz"
  echo 0 > "$TEST_POD_COUNT"
  if UPGRADE_DIRECTORY="$case_dir" bash "$root/scripts/helm-upgrade-keycloak.sh" \
    75e61b-test "$image" 26.6.10.redhat-00001 > "$case_dir/output" 2>&1; then
    echo 'Expected injected migration failure' >&2
    exit 1
  fi
  grep -q GZIP_CHECKED "$TEST_TRACE"
  grep -q FOOTER_CHECKED "$TEST_TRACE"
  grep -q MIGRATION_REACHED "$TEST_TRACE"
  jq -e --arg dump "$TEST_DUMP" '.backup==$dump and .phase=="migration" and
    .failure.operation=="Helm upgrade to one replica" and .failure.exit_code==42 and
    .failure.category=="timeout"' "$case_dir/record.json" >/dev/null
  if grep -q synthetic-secret "$case_dir/record.json" "$case_dir/output"; then
    echo 'Raw log content leaked into published diagnostics' >&2
    exit 1
  fi
done
case_dir="$work/preflight"
mkdir "$case_dir"
export TEST_MODE=preflight TEST_TRACE="$case_dir/trace" TEST_POD_COUNT="$case_dir/count"
if UPGRADE_DIRECTORY="$case_dir" bash "$root/scripts/helm-upgrade-keycloak.sh" \
  75e61b-test "$image" 26.6.10.redhat-00001 > "$case_dir/output" 2>&1; then
  echo 'Expected injected dry-run failure' >&2
  exit 1
fi
jq -e '.status=="failed" and .phase=="preflight" and .failure.operation=="Helm server dry-run" and
  .failure.exit_code==9 and .failure.category=="authorization denied"' "$case_dir/record.json" >/dev/null
if grep -q synthetic-secret "$case_dir/record.json" "$case_dir/output"; then
  echo 'Raw preflight log content leaked into published diagnostics' >&2
  exit 1
fi
echo 'Passed: pod-list failures stop before backup/migration; successful shutdown reaches the backup boundary.'
echo 'Passed: daily/weekly/monthly archives checked before migration; safe preflight and migration failure diagnostics retained.'
