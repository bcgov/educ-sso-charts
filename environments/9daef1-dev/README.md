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
oc -n 9daef1-dev apply -f environments/9daef1-dev/keycloak-egress.yaml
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

Backups run daily at 01:00 and strict restore verification runs at 04:00 in the
backup image's Pacific timezone. The verification command is
`./backup.sh -s -v all`; it starts the backup container's local PostgreSQL server
using the separate 10 GiB verification PVC. It does not restore into Patroni.
SQL errors must fail verification: do not add `-I` to silence failures.

Scheduled verification has not yet been validated in this staging deployment.
The stock PostgreSQL verifier may lack Spilo-specific extensions such as
`pg_stat_kcache`. A failed extension restore is a failed verification, requiring
a compatible verification image/environment before recoverability can be claimed.
Check the scheduled job's result; gzip/completion checks alone are insufficient.
The successful Dev-to-staging restore proves the selected snapshot could be
restored into PostgreSQL 15 with Spilo, not that every nightly archive has passed
the stock local verifier. The new schedule takes effect when these backup values
are deployed; repository review does not alter the running backup Deployment.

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

## Isolation after a Dev database import

The current staging copy retains the imported clients for a future end-to-end
rehearsal, but disables all 92 application clients and all eight external identity
providers. The 27 built-in administration/account clients remain enabled. Realm
frontend URLs and references to the Dev Keycloak host are changed to staging.
SMTP is unconfigured, copied offline sessions and registered client nodes are
cleared, and the imported default identity-provider redirect is removed.

`isolate-import.sql` records those database changes. Run it only through the
namespace-local backup container while all staging Keycloak servers are stopped;
do not apply it to Dev. The original imported backup is retained separately.

`keycloak-egress.yaml` permits Keycloak outbound traffic only to pods in
`9daef1-dev` and OpenShift DNS. It blocks external integrations, including Dev.
The staging values replace the API-dependent init container with a PostgreSQL
readiness check and explicitly disable the extension's SOAM/token endpoints.
Existing router ingress remains available for administration.

After import, local `staging-admin` access was re-established using the existing
namespace Secret. The temporary recovery account was removed. An authenticated
admin check verified all four realms; connection tests verified that the Dev
Route and an external HTTPS address were blocked without sending HTTP requests.

This isolation supports deployment/database-upgrade rehearsal. To validate Dev
APIs against staging later, explicitly enable the selected clients and configure
approved identity-provider, SOAM and application endpoints, then revise egress
permissions. The current isolation does not exercise those end-to-end flows.
