#!/usr/bin/env bash
# Real local Git/Helm, with offline release API substitutes.
set -euo pipefail
script=$(cd "$(dirname "$0")/.." && pwd)/scripts/publish-helm-charts.sh
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin" "$work/releases" "$work/repo/charts/fixture"
export TEST_RELEASES="$work/releases" TEST_TRACE="$work/trace"
: > "$TEST_TRACE"
git init --bare -q "$work/remote.git"
git -C "$work/repo" init -q -b main
git -C "$work/repo" config user.name 'Publishing test'
git -C "$work/repo" config user.email 'publishing@example.invalid'
git -C "$work/repo" remote add origin "$work/remote.git"
cat > "$work/repo/charts/fixture/Chart.yaml" <<'YAML'
apiVersion: v2
name: fixture
version: 1.0.0
YAML
git -C "$work/repo" add .
git -C "$work/repo" commit -qm fixture
helm package "$work/repo/charts/fixture" --destination "$TEST_RELEASES" >/dev/null
cp "$TEST_RELEASES/fixture-1.0.0.tgz" "$work/original.tgz"
cat > "$work/bin/cr" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
case "$1" in
  package) helm package "$2" --destination "$4" >/dev/null ;;
  upload) [[ " $* " == *' --skip-existing '* ]] ;;
  *) exit 90 ;;
esac
SH
cat > "$work/bin/gh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
asset="$TEST_RELEASES/fixture-1.0.0.tgz"
case "$1 ${2:-}" in
  'api --paginate') echo fixture-1.0.0 ;;
  'release view')
    if [[ -f "$asset" ]]; then echo fixture-1.0.0.tgz; fi
    ;;
  'release upload')
    [[ "$*" != *--clobber* && ! -f "$asset" ]]
    cp "${!#}" "$asset"
    echo UPLOAD >> "$TEST_TRACE"
    ;;
  'release download')
    while [[ "$1" != --dir ]]; do shift; done
    cp "$asset" "$2/"
    ;;
  *) echo "Unexpected gh command: $*" >&2; exit 90 ;;
esac
SH
chmod +x "$work/bin/cr" "$work/bin/gh"
export PATH="$work/bin:$PATH" GITHUB_REPOSITORY=fixture/charts CR_TOKEN=offline
cd "$work/repo"
bash "$script" > "$work/first.log" 2>&1
cmp "$work/original.tgz" "$TEST_RELEASES/fixture-1.0.0.tgz"
if grep -q UPLOAD "$TEST_TRACE"; then
  echo 'Existing release asset was overwritten' >&2
  exit 1
fi
git show origin/gh-pages:index.yaml > "$work/index.yaml"
expected=$(shasum -a 256 "$TEST_RELEASES/fixture-1.0.0.tgz" | cut -d ' ' -f 1)
[[ $(yq '.entries.fixture[0].digest' "$work/index.yaml") == "$expected" ]]

# Simulate a release object whose asset upload failed, then retry twice.
mv "$TEST_RELEASES/fixture-1.0.0.tgz" "$work/previous.tgz"
bash "$script" > "$work/repair.log" 2>&1
[[ $(grep -c UPLOAD "$TEST_TRACE") == 1 ]]
bash "$script" > "$work/retry.log" 2>&1
[[ $(grep -c UPLOAD "$TEST_TRACE") == 1 ]]
git show origin/gh-pages:index.yaml > "$work/index.yaml"
expected=$(shasum -a 256 "$TEST_RELEASES/fixture-1.0.0.tgz" | cut -d ' ' -f 1)
[[ $(yq '.entries.fixture[0].digest' "$work/index.yaml") == "$expected" ]]
echo 'Passed: Pages bootstrap, published-asset preservation, missing-archive repair, retry, and index checksums.'
