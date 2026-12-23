#!/usr/bin/env bash
# Execute the publishing step offline and verify the digest handed to Helm.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir "$work/bin"
cat > "$work/bin/docker" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
case "$1" in
  tag|push) exit 0 ;;
  image) printf '%s\n' "$EXPECTED_DIGEST" ;;
  *) exit 90 ;;
esac
SH
chmod +x "$work/bin/docker"
yq -r '.jobs.build-and-push-image.steps[] | select(.name == "Publish tested image") | .run' \
  "$root/.github/workflows/publish-image-keycloak.yml" > "$work/publish.sh"
export EXPECTED_DIGEST=ghcr.io/bcgov/soam@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
export KEYCLOAK_VERSION=26.6.10 MAVEN_VERSION=26.6.10.redhat-00001 BASE_IMAGE=verified-base
export GITHUB_RUN_ID=123 GITHUB_RUN_ATTEMPT=1 GITHUB_SHA=fixture GITHUB_STEP_SUMMARY="$work/summary"
PATH="$work/bin:$PATH" bash "$work/publish.sh" 2> "$work/stderr"
[[ ! -s "$work/stderr" ]]
printf -- '- Promote this image: `%s`\n' "$EXPECTED_DIGEST" > "$work/expected"
grep -F -- '- Promote this image:' "$work/summary" > "$work/actual"
cmp "$work/expected" "$work/actual"
echo 'Passed: publishing summary prints the exact digest without executing it.'
