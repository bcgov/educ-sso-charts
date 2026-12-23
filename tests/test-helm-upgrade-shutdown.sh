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
    if [[ " $* " != *' --dry-run=server '* ]]; then
      echo MIGRATION_REACHED >> "$TEST_TRACE"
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
  'get -f') cat "$TEST_FIXTURE" ;;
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
    exit 42
    ;;
  *) echo "Unexpected fake oc invocation: $*" >&2; exit 90 ;;
esac
SH
chmod +x "$work/bin/helm" "$work/bin/oc"
export PATH="$work/bin:$PATH"
image=ghcr.io/bcgov/soam@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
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
    ! grep -q BACKUP_REACHED "$TEST_TRACE"
    grep -q 'Simulated API failure' "$case_dir/output"
    jq -e '.status=="failed" and .phase=="stop"' "$case_dir/record.json" >/dev/null
    [[ $(cat "$TEST_POD_COUNT") == "$fail_call" ]]
    if [[ "$fail_call" == 2 ]]; then grep -q WAIT_REACHED "$TEST_TRACE"; fi
  fi
  ! grep -q MIGRATION_REACHED "$TEST_TRACE"
done
echo 'Passed: pod-list failures stop before backup/migration; successful shutdown reaches the backup boundary.'
