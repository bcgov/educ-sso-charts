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
export GH_TOKEN="$CR_TOKEN"
# A release may exist even though its previous archive upload failed. Repair only
# the missing asset; never use --clobber on an immutable published chart version.
for archive in "$work/packages/"*.tgz; do
  name=${archive##*/}
  tag=${name%.tgz}
  assets=$(gh release view --repo "$GITHUB_REPOSITORY" --json assets --jq '.assets[].name' -- "$tag")
  if ! printf '%s\n' "$assets" | grep -Fxq -- "$name"; then
    gh release upload --repo "$GITHUB_REPOSITORY" -- "$tag" "$archive"
  fi
done
# Old chart-releaser versions hash local packages even when upload was skipped.
# Index the actual published assets, including releases from before this workflow.
gh api --paginate "repos/$GITHUB_REPOSITORY/releases" \
  --jq '.[] | select(.draft == false) | select(any(.assets[]; .name | endswith(".tgz"))) | .tag_name' \
  > "$work/releases"
git show origin/gh-pages:index.yaml > "$work/index.yaml"
count=0
while IFS= read -r tag; do
  count=$((count + 1))
  directory="$work/release-$count"
  mkdir "$directory"
  gh release download --repo "$GITHUB_REPOSITORY" --pattern '*.tgz' --dir "$directory" -- "$tag"
  helm repo index "$directory" \
    --url "https://github.com/$GITHUB_REPOSITORY/releases/download/$tag" \
    --merge "$work/index.yaml"
  mv "$directory/index.yaml" "$work/index.yaml"
done < "$work/releases"
[[ "$count" -gt 0 ]]

# Preserve other Pages files and publish the repaired index in one atomic commit.
export GIT_INDEX_FILE="$work/git-index"
git read-tree origin/gh-pages
blob=$(git hash-object -w "$work/index.yaml")
git update-index --add --cacheinfo "100644,$blob,index.yaml"
tree=$(git write-tree)
parent=$(git rev-parse origin/gh-pages)
if [[ "$tree" != $(git rev-parse 'origin/gh-pages^{tree}') ]]; then
  commit=$(git commit-tree "$tree" -p "$parent" -m 'chore: update Helm repository index')
  git push origin "$commit:refs/heads/gh-pages"
fi
