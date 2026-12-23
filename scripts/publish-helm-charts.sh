#!/usr/bin/env bash
# Publish immutable chart versions and repair the index even after a partial run.
set -euo pipefail
: "${GITHUB_REPOSITORY:?Repository owner/name required}"
: "${CR_TOKEN:?GitHub release token required}"
root=$(git rev-parse --show-toplevel)
cd "$root"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir "$work/packages"

# ls-remote returns 2 only when the requested branch is absent; API errors abort.
if git ls-remote --exit-code --heads origin gh-pages > "$work/pages-ref"; then
  echo 'Using existing gh-pages branch'
else
  result=$?
  if [[ "$result" != 2 ]]; then exit "$result"; fi
  # A root commit avoids copying application code or workflow files onto Pages.
  blob=$(printf 'apiVersion: v1\nentries: {}\n' | git hash-object -w --stdin)
  tree=$(printf '100644 blob %s\tindex.yaml\n' "$blob" | git mktree)
  commit=$(git commit-tree "$tree" -m 'chore: initialize Helm repository index')
  git push origin "$commit:refs/heads/gh-pages"
fi
git fetch origin gh-pages:refs/remotes/origin/gh-pages

# A partial run may already have tagged HEAD. Always package the current charts.
for metadata in charts/*/Chart.yaml; do
  chart=${metadata%/Chart.yaml}
  helm dependency build --skip-refresh "$chart"
  cr package "$chart" --package-path "$work/packages"
done
owner=${GITHUB_REPOSITORY%%/*}
repo=${GITHUB_REPOSITORY#*/}
cr upload --owner "$owner" --git-repo "$repo" --commit "$(git rev-parse HEAD)" \
  --package-path "$work/packages" --skip-existing
# Read release assets and merge the existing index, retaining historical charts.
cr index --owner "$owner" --git-repo "$repo" --package-path "$work/packages" \
  --index-path "$work/index.yaml" --push
