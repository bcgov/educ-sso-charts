# Helm upgrade workflow for Keycloak

[EDO-260](https://eccbc.atlassian.net/browse/EDO-260) uses the existing image build
and Helm charts. Build once, then Helm upgrade Dev, Test and Prod with the same
tested image digest. This workflow supports the Keycloak 26 extension.

## Build the server and extension together

Run **Create and publish Keycloak Docker image** with:

| Input | Example |
| --- | --- |
| `keycloak_version` | `26.6.10` |
| `redhat_image` | `registry.redhat.io/rhbk/keycloak-rhel9:26.6-28` |

The Red Hat image tag is a separate release number; choose it from the vendor
advisory/catalog. The workflow resolves it to a digest, checks the reported
Keycloak version, and reads the matching bundled Maven version, such as
`26.6.10.redhat-00001`.

`docker/keycloak/Dockerfile-26` compiles `docker/keycloak/extensions-26` with
`mvn -Dkeycloak.version=…`, copies the provider JAR into the matching server,
and runs `kc.sh build`. The Netty exclusion remains in the extension POM.
A real HTTP smoke test checks readiness, OIDC discovery, and the admin console
before the image is published to `ghcr.io/bcgov/soam`.

Copy the digest from **Promote this image** in the build summary. A unique tag
contains the server version, workflow run ID, and attempt.

## Helm upgrade an existing environment

Run **Helm upgrade Keycloak** with:

| Input | Value |
| --- | --- |
| `namespace` | `75e61b-dev`, `75e61b-test`, `75e61b-prod`, or an existing isolated test namespace |
| `image` | The tested `ghcr.io/bcgov/soam@sha256:…` digest |
| `url` | Leave empty for Dev/Test/Prod; supply the canonical HTTPS URL ending in `/auth` for an alternate namespace |

The version is read from the selected image. It is passed into both Helm values
and the packaged chart's `appVersion`; operators do not need to synchronize
Dockerfile, POM, and chart version strings manually.

The workflow performs these steps:

1. Pull and check the candidate image. Read the existing Helm release and live
   resources. Perform a server-side Helm dry run before downtime.
2. Record the old image and replica count, scale Keycloak to zero, and wait for
   all old pods to stop.
3. Use the existing backup container to run `/backup.sh -1`. Record the exact new
   archive and check its gzip integrity and PostgreSQL completion marker.
4. Helm upgrade to one Keycloak replica and wait for readiness and master realm
   OIDC discovery. This is when Keycloak may migrate the schema.
5. Helm upgrade to the original replica count and repeat the readiness/discovery
   checks. The final Helm release records the selected image, version, hostname,
   probes and original replica count.

Database archive checks do not perform a restore. The archive stays on the
namespace's backup PVC. Download `record.json` from the workflow artifacts for
the old/new image, original replica count, backup path and result.
The record also includes the Helm revision present before this workflow started.
Archive detection supports daily, weekly and monthly retention folders. On failure,
the record includes the phase, operation, exit code and a fixed error category,
including failures during the Helm dry run before downtime. The same safe
diagnostic appears in the workflow log. Raw Helm/backup logs and resource
snapshots stay private to the local working directory and are not uploaded;
they can contain credentials. Runner-local raw files disappear after the job.

Test first-time and returning brokered logins, SOAM and tenant claims, refresh,
logout and consuming applications before promoting the same digest to the next
environment. The smoke tests do not cover those authenticated flows.

## How Patroni is preserved

The existing Helm release owns both Keycloak and Patroni. Keep that release and
its dependency enabled. Removing the Patroni dependency during an upgrade could
delete resources owned by the previous release.

The workflow uses Helm 3's post-renderer feature. Immediately before each Helm
upgrade, it reads the live resources already recorded in the release. The
post-renderer retains that complete resource inventory and changes only these
fields in the existing Keycloak Deployment:

- Image and Keycloak version labels.
- Liveness/readiness probes.
- Canonical hostname and management-interface environment variables.
- Replica count.

Patroni's StatefulSet, Services, credentials, PVCs and all other release resources
are retained from the live snapshot. It also retains manually added Keycloak
settings, including SOAM URLs, credentials, resources and volumes. The database
setup hook is skipped with `--no-hooks`.

Helm stores the resulting full manifest in its release history. The image and
version are also stored in Helm values, so this approach avoids the previous
image-only patch drifting from the Helm release.

Use this post-renderer consistently for Keycloak image upgrades. An ordinary full
chart reconciliation is a separate infrastructure change and could alter Patroni
or replace manually maintained settings. An upgrade requiring new volumes,
Services or provider configuration beyond the controlled fields needs a chart
review and a full reconciliation plan.

The workflow stops before downtime if the existing release does not contain
exactly one matching Keycloak Deployment or if a recorded resource is missing.
It does not automatically adopt standalone resources or repair an empty legacy
Helm release.

## What is parameterized?

| Layer | Setting |
| --- | --- |
| Build action | `keycloak_version` and `redhat_image` inputs |
| Docker build | `KEYCLOAK_IMAGE` and `KEYCLOAK_VERSION` build arguments |
| Maven | Required `-Dkeycloak.version` supplied by the Docker build |
| Helm image | `image.reference`, accepting the complete digest-pinned reference |
| Helm labels | `keycloak.version` |
| Helm application version | `helm package --app-version` |
| Public URL | `keycloak.hostname` |
| Management probes | `charts/keycloak/values-upgrade.yaml` |

The Helm chart's `version` is its own package version, separate from Keycloak's
server/Maven version. The Patroni dependency points to `file://../patroni`, so
builds use the chart checked into this repository.

The Dockerfile has no default Keycloak base image or Maven version, and chart
values have no default Keycloak image tag or server version. The build action's
editable inputs select the base; promotion discovers the version from the tested
image. Helm rendering fails with a clear message if the image or server version
is missing. `appVersion` is added when the workflow packages the chart.

The Maven builder/JDK, build plugins and Patroni image have their own independent
version pins. The inherited WildFly XML configuration is disabled for fresh
Keycloak 26 installs; its subsystem schema numbers do not identify the Keycloak
server version. The upgrade post-renderer still preserves any existing legacy
ConfigMap and mounts already owned by the release.

## GitHub setup

Keep the existing `REDHAT_USERNAME` and `REDHAT_PASSWORD` repository secrets.
The image build publishes with `GITHUB_TOKEN`.

Create a GitHub environment for each target namespace with:

- `OPENSHIFT_SERVER`, e.g. `https://api.silver.devops.gov.bc.ca:6443`.
- `OPENSHIFT_TOKEN`, using the team's namespace-scoped Helm deployment account.

The account needs Helm release-storage permissions, access to the existing release
resources and their live state, Keycloak scaling permissions, and exec access to
the backup pod. Configure environment branch restrictions and Prod reviewers
according to the team's maintenance process. Runs for one namespace queue rather
than cancelling each other.

## Alternate namespace

The dedicated staging namespace has [provisioning values and instructions](../environments/9daef1-dev/README.md).

An alternate namespace needs its own Helm-managed `sso-keycloak`, namespace-local
`sso-patroni:5432/ssokeycloak`, backup Deployment, credentials and Route. Provision
it once with the charts and environment values. A restored copy of an existing
database can be prepared separately for migration rehearsals. Ensure its
identity-provider callbacks, SOAM endpoints and email settings target test systems.

The script defaults to release/Deployment `sso-keycloak`. A local operator can
set `HELM_RELEASE` and `KEYCLOAK_DEPLOYMENT` for an existing alternate release.
There is no database copy or restore step in the upgrade workflow.

### Proposed rehearsal: beta namespace behind the Dev hostname

**Status: proposal for a future rehearsal. Routing changes are outside the current
upgrade action.**

The proposed approach is to deploy the candidate in an isolated beta namespace,
then temporarily serve it through
`https://soam-dev.apps.silver.devops.gov.bc.ca/auth`. Dev applications that use
that public URL could exercise the candidate without changing their Keycloak
configuration. Applications using namespace-specific service addresses or other
hostnames need separate consideration.

Preparation and cutover would be a planned Dev maintenance operation:

1. Give beta its own Patroni database and credentials. Use an appropriately
   protected Dev database copy so realms, client IDs/secrets and signing keys
   match the applications' configuration. Keep the original Dev database intact.
   Old and new Keycloak versions must not share a database during the rehearsal.
2. Rehearse the schema migration and backend health in beta. Configure its SOAM
   endpoints, identity providers, callbacks and email behavior for Dev testing.
   Before cutover, test the beta backend directly or through an isolated test
   address. Calling the normal Dev hostname at this point still tests the original
   Dev instance, so the current workflow's public discovery check alone cannot
   verify beta. The exact pre-cutover verification method remains to be designed.
3. Arrange a controlled handoff of the existing Dev hostname to beta through a
   platform-supported routing mechanism. Confirm Silver's route-admission policy
   first. OpenShift's default strict hostname ownership prevents competing claims
   across namespaces; a Route also targets a Service within its own namespace.
   Creating a second Route with the same hostname is not a dependable switch.
   The cutover mechanism and any interruption need platform review; no cluster-wide
   admission-policy change is proposed here.
4. Serve the candidate with the canonical Dev hostname, `/auth` path, expected
   realm issuers, TLS and proxy settings. Check realm-level frontend URLs too.
   Verify the admitted route reaches beta, then check discovery, signing keys,
   token validation, brokered sign-in, refresh, logout and the actual Dev APIs.
   Matching the hostname avoids application configuration changes, but does not
   establish that existing tokens or browser sessions will survive the switch.
5. Plan the return to the original Dev backend before starting the test window.
   The two databases can diverge after the snapshot. Decide whether beta writes
   are disposable or how they would be reconciled, and allow for users signing
   in again. Switching traffic back does not merge beta changes into Dev's
   original database or undo beta's schema migration.

This is a proposal to test application compatibility with a stable public URL.
It still needs a concrete hostname-handoff procedure and a decision about Dev
writes during the rehearsal. The existing upgrade action does not perform that
handoff or synchronize the databases.

References:
[OpenShift route admission and namespace ownership](https://docs.redhat.com/en/documentation/openshift_container_platform/4.18/html-single/networking_operators/networking_operators),
[Keycloak hostname and endpoint configuration](https://www.keycloak.org/server/hostname).

ArgoCD is not needed. If ArgoCD already manages the Deployment, coordinate its
self-healing before this maintenance operation.

## Recovery

A failed backup leaves Keycloak stopped with the old image. Inspect the backup
failure, then restore the recorded replica count if aborting before migration.

A failed Helm upgrade can leave the new image running or a Helm revision marked
failed. Inspect `helm status`, pod health and migration logs. Automatic Helm
rollback and `--atomic` are intentionally omitted.

Helm provides an explicit rollback to a chosen revision. Use the
`previous_helm_revision` in `record.json` as the starting point for review, and
confirm that revision's image and settings match the working pre-upgrade instance.
Historical manual Deployment edits can make Helm history differ from what was
actually running. This workflow creates two Helm revisions, so the immediately
previous revision can be the new image at one replica; do not use the default
rollback target without checking it.

`helm rollback` replays the stored manifest for the entire release and does not
run this workflow's post-renderer. Before rollback, compare the target revision's
Patroni resources with the live resources. If they differ, prepare an explicitly
reviewed recovery rather than replaying changes to the database infrastructure.

After confirming the database is compatible with the target image, the Helm
commands are:

```sh
namespace=75e61b-dev                 # choose the environment being recovered
release=sso-keycloak
revision=<verified-pre-upgrade-revision>

helm history "$release" --namespace "$namespace"
helm rollback "$release" "$revision" \
  --namespace "$namespace" --no-hooks --wait --timeout 15m
```

For a change that is confirmed to leave the schema compatible, a reviewed Helm
rollback can be sufficient. For a schema migration, complete the database
recovery below before running the rollback command: it can start the old server.

Once the new server has migrated the schema, rollback requires stopping Keycloak,
restoring the recorded pre-upgrade database with the team's recovery procedure,
then restoring the old image/settings before starting its replicas. Helm history
alone cannot undo database changes. Restores require a separate operator decision.

Archive integrity and completion checks are not a test restore. The stock backup
container's verifier previously lacked the `pg_stat_kcache` extension used by
Spilo. A compatible isolated restore test is the way to verify recoverability.

## Local use and checks

Use Helm 3.18.6 and yq 4.45.4 from `.tool-versions`.

```sh
bash tests/test-helm-keycloak-upgrade.sh
bash tests/test-helm-upgrade-shutdown.sh
bash tests/test-helm-image-summary.sh
helm lint charts/keycloak -f charts/keycloak/values-upgrade.yaml \
  --set-string image.reference=ghcr.io/bcgov/soam@sha256:<tested-digest> \
  --set keycloak.version=26.6.10.redhat-00001
for script in scripts/*.sh tests/test-helm-*.sh; do
  bash -n "$script"
done
```

The renderer tests require explicit deletion of inactive probe handlers and old
hostname `valueFrom` fields, so Helm's three-way merge cannot retain conflicting
live settings. The shutdown tests inject pod-list API failures and verify that
the script stops before backup or migration. Both tests run offline.

The chart always renders management path `/`, scheme `http` and port `9000` to
match its probes. Custom `extraEnvs` lists retain their SOAM settings; entries for
these three chart-owned management variables are ignored to avoid duplicate or
conflicting settings, including when reusing older release values.
When `keycloak.hostname` is supplied, it also takes precedence over any older
`KC_HOSTNAME` entry in `extraEnvs`. When it is unset, the chart retains that
extra-env entry, including a `valueFrom` source.

The optional `Dockerfile-26-perf` also requires `KEYCLOAK_IMAGE` and
`KEYCLOAK_VERSION` build arguments from the base-image verification step. Its
additional `BENCHMARK_VERSION` argument selects a compatible Keycloak benchmark
release containing `keycloak-benchmark-dataset-<version>.jar`. This performance
image is separate from the standard image publishing action; validate the chosen
benchmark release before using it.

With the target OpenShift login already selected, the local equivalent of the
deployment action is:

```sh
bash scripts/helm-upgrade-keycloak.sh \
  75e61b-dev \
  ghcr.io/bcgov/soam@sha256:<tested-digest> \
  26.6.10.redhat-00001
```

That command enters a maintenance window, takes a backup and performs the Helm
upgrade. It requires a real existing release; the regression test uses only local
fixtures and has no OpenShift connection.

References:
[Helm post-rendering](https://helm.sh/docs/topics/advanced/),
[Helm upgrade](https://helm.sh/docs/v3/helm/helm_upgrade/),
[Helm rollback](https://helm.sh/docs/v3/helm/helm_rollback/),
[Red Hat upgrade guide](https://docs.redhat.com/en/documentation/red_hat_build_of_keycloak/26.6/html/upgrading_guide/upgrading),
[backup container](https://github.com/bcgov/backup-container).
