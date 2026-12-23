# Keycloak staging: 9daef1-dev

This namespace is dedicated to disposable Keycloak upgrade rehearsals. These
values create two Keycloak replicas, three PostgreSQL 15 Patroni members, and a
backup Deployment. Persistent storage totals 51 GiB of the 64 GiB namespace quota.
The baseline is the SOAM image built from commit `571e721`, pinned by its linux/amd64
digest, reporting `26.6.10.redhat-00001`.

All commands below explicitly target **9daef1-dev**. Run from the repository root
with Helm 3.18.6. They assume an already-prepared namespace; they do not reset or
delete existing resources.

```sh
helm dependency build --skip-refresh charts/keycloak
helm install sso-keycloak charts/keycloak \
  --namespace 9daef1-dev --values environments/9daef1-dev/keycloak.yaml \
  --timeout 12m
oc -n 9daef1-dev rollout status statefulset/sso-patroni --timeout=10m
oc -n 9daef1-dev rollout status deployment/sso-keycloak --timeout=10m

helm install sso-keycloak-backup-storage backup-storage \
  --repo https://bcgov.github.io/helm-charts --version 0.1.19 \
  --namespace 9daef1-dev --values environments/9daef1-dev/backup.yaml \
  --wait --timeout 10m
```

The database-init hook waits for PostgreSQL before creating the application
database. Do not add `--wait` to the first Keycloak install: its post-install
database hook must run before Keycloak can become ready.

- Admin console: <https://sso-keycloak-9daef1-dev.apps.silver.devops.gov.bc.ca/auth/admin/master/console/>
- Admin username: `staging-admin`.
- Generated admin password: key `password` in namespace-local Secret
  `sso-keycloak-admin`; retrieve it securely through the OpenShift console or CLI.
- Backup Deployment: `backup-sso-keycloak-backup-storage`, container `backup-storage`.
- Backup target: `sso-patroni:5432/ssokeycloak`, using `sso-patroni-appusers`.
- Backup archives: `/backups`, with rolling daily/weekly/monthly retention.
- Verification storage is separate from the database PVCs.

To take a backup without restoring anything:

```sh
oc -n 9daef1-dev exec deployment/backup-sso-keycloak-backup-storage \
  -c backup-storage -- /backup.sh -1
```

Realm import and isolated recovery testing are separate operations. No Dev data
is copied by these installation commands. Review external identity providers,
email and API endpoints before importing realm configuration.

For the [upgrade workflow](../../docs/keycloak-upgrade.md), use namespace
`9daef1-dev` and URL
`https://sso-keycloak-9daef1-dev.apps.silver.devops.gov.bc.ca/auth`. Set up the
matching GitHub environment and its namespace-scoped OpenShift credentials
separately. Reusing the same baseline image tests deployment plumbing; a newer
image is needed to rehearse a version migration.

## Initial provisioning check: 2026-12-23

Keycloak was ready at 2/2 replicas, Patroni at 3/3, and backup at 1/1. Only the
fresh `master` realm was present. The initial database backup was 56 KiB for a
13 MB database:

`/backups/daily/2026-12-23/sso-patroni-ssokeycloak_2026-12-23_14-49-46.sql.gz`

Gzip integrity and the PostgreSQL dump-completion marker passed. No database
restore or realm import was performed. A real Helm post-renderer update retained
the Patroni StatefulSet specification and all six PVC identities unchanged.
