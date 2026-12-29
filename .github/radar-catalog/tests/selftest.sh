#!/usr/bin/env bash
# Tests for the Radar catalog scripts. Uses the upstream catalog's history as
# fixtures, so run it from a clone that has upstream commits.
#
# Usage: selftest.sh CATALOG_GIT_DIR
# Env: SKIP_NETWORK=true skips the tests that call the GitHub API.
set -uo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source-path=SCRIPTDIR source=../lib.sh
source "${here}/lib.sh"

repo="${1:?a git clone of the catalog with upstream history}"
# Catalog commits used as fixtures: right after Radar 1.22.2 and 1.23.1 merged.
AFTER_1_22_2=aa036b9
AFTER_1_23_1=ad54a8b
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
failures=0

pass() { echo "ok   $1"; }
fail() {
  echo "FAIL $1"
  failures=$((failures + 1))
}

# expect_ok NAME CMD...: CMD succeeds.
expect_ok() {
  local name="$1"
  shift
  if out=$("$@" 2>&1); then pass "$name"; else
    fail "$name"
    echo "$out" | tail -15
  fi
}

# expect_fail NAME PATTERN CMD...: CMD fails and its output matches PATTERN.
expect_fail() {
  local name="$1" pattern="$2"
  shift 2
  if out=$("$@" 2>&1); then
    fail "$name (succeeded)"
  elif grep -qE "$pattern" <<<"$out"; then
    pass "$name"
  else
    fail "$name (wrong error)"
    echo "$out" | tail -15
  fi
}

# checkout COMMIT DIR: the catalog's files at COMMIT.
checkout() {
  mkdir -p "$2"
  git -C "$repo" archive "$1" applications apptests just | tar -x -C "$2"
}

echo "--- version helpers"
expect_ok "1.23.10 is newer than 1.23.9" semver_gt 1.23.10 1.23.9
expect_fail "1.23.9 is not newer than 1.23.10" "" semver_gt 1.23.9 1.23.10
expect_fail "a version is not newer than itself" "" semver_gt 1.23.1 1.23.1
expect_fail "prereleases are not proposed" "" is_semver 1.24.0-rc.1
expect_ok "X.Y.Z is a version" is_semver 1.24.0

echo "--- generate.sh"
checkout "$AFTER_1_22_2" "${tmp}/c1"
checkout "$AFTER_1_23_1" "${tmp}/c2"
expect_ok "generates 1.23.1 from 1.22.2" "${here}/generate.sh" "${tmp}/c1" 1.22.2 1.23.1
# The one line people removed by hand in the real 1.23.1 is the only difference.
golden=$(diff -r "${tmp}/c1/applications/radar/1.23.1" "${tmp}/c2/applications/radar/1.23.1" | grep -E '^[<>]')
# shellcheck disable=SC2016 # a literal line from the catalog
if [[ $golden == '<       clusterName: ${clusterName:=}' ]]; then pass "matches the real 1.23.1 apart from the hand-made change"; else
  fail "matches the real 1.23.1 apart from the hand-made change"
  echo "$golden"
fi
expect_fail "refuses to overwrite an existing version" "already exists" "${here}/generate.sh" "${tmp}/c2" 1.22.2 1.23.1
expect_fail "refuses a base that isn't in the catalog" "No catalog folder" "${here}/generate.sh" "${tmp}/c2" 1.99.0 1.99.1

# A Radar version equal to a Kubernetes version in .bloodhound.yml (1.33.0).
checkout "$AFTER_1_23_1" "${tmp}/c3"
"${here}/generate.sh" "${tmp}/c3" 1.23.1 1.33.0 >/dev/null
expect_ok "a version equal to a Kubernetes version still generates" "${here}/generate.sh" "${tmp}/c3" 1.33.0 1.33.1
if cmp -s "${tmp}/c3/applications/radar/1.33.0/.bloodhound.yml" "${tmp}/c3/applications/radar/1.33.1/.bloodhound.yml"; then
  pass "leaves the Kubernetes versions in .bloodhound.yml alone"
else fail "leaves the Kubernetes versions in .bloodhound.yml alone"; fi

# A field carrying the version that the generator doesn't know about.
checkout "$AFTER_1_23_1" "${tmp}/c4"
echo "  appVersion: 1.23.1" >>"${tmp}/c4/applications/radar/1.23.1/helmrelease/dashboard-cm.yaml"
expect_fail "fails on a version field it doesn't know" "still in the new folder" "${here}/generate.sh" "${tmp}/c4" 1.23.1 1.23.2

echo "--- check_substitution.py"
expect_fail "catches the null clusterName that broke NKP 2.18" "nkp-2.18 outer: postBuild.substitute.clusterName is None" \
  python3 "${here}/check_substitution.py" "${tmp}/c1/applications/radar/1.22.2"
expect_ok "accepts 1.23.1 for NKP 2.18 and 2.19" python3 "${here}/check_substitution.py" "${tmp}/c2/applications/radar/1.23.1"
expect_ok "Flux substitution operators" python3 -c "
import sys; sys.path.insert(0, '${here}')
from fluxsubst import substitute as s
v = {'a': 'x', 'e': ''}
assert s('\${a}', v) == 'x' and s('\${b}', v) == ''
assert s('\${b:=d}', v) == 'd' and s('\${e:=d}', v) == 'd' and s('\${e=d}', v) == ''
assert s('\${a:-d}', v) == 'x' and s('\${b-d}', v) == 'd'
assert s('\${a:+y}', v) == 'y' and s('\${b+y}', v) == ''
"

echo "--- apptest.sh ordering guard"
checkout "$AFTER_1_23_1" "${tmp}/c5"
cp -R "${tmp}/c5/applications/radar/1.23.1" "${tmp}/c5/applications/radar/1.23.9"
cp -R "${tmp}/c5/applications/radar/1.23.1" "${tmp}/c5/applications/radar/1.23.10"
expect_fail "refuses when text order would test the wrong upgrade" "order folders as text" \
  "${here}/apptest.sh" "${tmp}/c5" 1.23.9 1.23.10 "${tmp}/logs"

echo "--- pr-body.sh"
mkdir -p "${tmp}/ev"
printf 'APP    VERSION  METADATA  APP MANIFESTS  ERROR\nradar  1.23.1   ✓         ✓\nAll 1 application(s) passed validation\n' >"${tmp}/ev/nkp-validate.txt"
expect_ok "writes the description" "${here}/pr-body.sh" 1.23.1 1.22.2 "${tmp}/ev/nkp-validate.txt" https://example.invalid/run "${tmp}/body.md"
if grep -q 'Adds Radar 1.23.1' "${tmp}/body.md" && grep -q 'passed validation' "${tmp}/body.md" && ! grep -q $'\xe2\x80\x94' "${tmp}/body.md"; then
  pass "description has the version and the validation table"
else fail "description has the version and the validation table"; fi

echo "--- publish.sh dry run"
# Uses the local clone, so nothing reaches GitHub.
pub_env=(env CATALOG_GIT_URL="$repo" VERSION=1.23.1 BASE=1.22.2 BASE_SHA="$(git -C "$repo" rev-parse "$AFTER_1_22_2")"
  BODY_FILE="${tmp}/body.md" RUN_URL=https://example.invalid/run FORK_REPO=example-org/catalog-fork)
expect_ok "writes the pull request preview" "${pub_env[@]}" DRY_RUN=true PREVIEW_DIR="${tmp}/preview" "${here}/publish.sh"
expect_fail "a dry run needs somewhere to write the preview" "needs PREVIEW_DIR" "${pub_env[@]}" DRY_RUN=true "${here}/publish.sh"
git -C "$repo" worktree add -q --detach "${tmp}/c7" "$AFTER_1_22_2"
if git -C "${tmp}/c7" apply "${tmp}/preview/changes.patch" &&
  diff -r "${tmp}/c7/applications/radar/1.23.1" "${tmp}/c1/applications/radar/1.23.1" >/dev/null; then
  pass "the preview's patch applies to the catalog and adds the tested folder"
else fail "the preview's patch applies to the catalog and adds the tested folder"; fi
git -C "$repo" worktree remove --force "${tmp}/c7"
expect_ok "the commit request adds exactly the tested files" python3 -I -c "
import base64, json, os, sys
root, req = sys.argv[1], json.load(open(sys.argv[2]))
inp = req['variables']['input']
sent = {a['path']: base64.b64decode(a['contents']) for a in inp['fileChanges']['additions']}
want = {}
for d, _, fs in os.walk(os.path.join(root, 'applications/radar/1.23.1')):
    for f in fs:
        full = os.path.join(d, f)
        want[os.path.relpath(full, root)] = open(full, 'rb').read()
assert sent == want, sorted(set(sent) ^ set(want))
assert inp['branch'] == {'repositoryNameWithOwner': 'example-org/catalog-fork', 'branchName': 'radar-1.23.1'}
assert inp['message']['headline'] == 'feat(catalog): add Radar 1.23.1'
" "${tmp}/c1" "${tmp}/preview/requests/create-commit.json"
expect_ok "the pull request request carries the description, ready for review" python3 -I -c "
import json, sys
pr = json.load(open(sys.argv[1]))
assert pr['body'] == open(sys.argv[2]).read()
assert pr['head'] == 'example-org:radar-1.23.1' and pr['base'] == 'main' and pr['draft'] is False
" "${tmp}/preview/requests/open-pull-request.json" "${tmp}/body.md"
cp -R "${tmp}/preview" "${tmp}/preview-edited"
sed -i.bak 's/add Radar 1.23.1/add Radar 9.9.9/' "${tmp}/preview-edited/requests/open-pull-request.json"
expect_fail "a real run refuses to send anything other than the preview" "differs from the preview" \
  "${pub_env[@]}" GH_TOKEN=unused PREVIEW_DIR="${tmp}/preview-edited" "${here}/publish.sh"

echo "--- resolve.sh, releases without a chart"
# Stand-ins for gh and curl. RELEASES holds "<version> <published_at> <GHCR status>" lines.
mkdir -p "${tmp}/bin"
cat >"${tmp}/bin/gh" <<'STUB'
#!/usr/bin/env bash
case "$*" in
  "pr list"*) ;;
  *"releases?per_page"*) awk '{print $1, $2}' <<<"$RELEASES" ;;
  *releases/tags/v*)
    version=$(sed -E 's|.*releases/tags/v([0-9.]+).*|\1|' <<<"$*")
    awk -v v="$version" '$1 == v {printf "{\"draft\":false,\"prerelease\":false,\"published_at\":\"%s\"}\n", $2}' <<<"$RELEASES" ;;
  *) echo "unexpected: gh $*" >&2; exit 1 ;;
esac
STUB
cat >"${tmp}/bin/curl" <<'STUB'
#!/usr/bin/env bash
url="${*: -1}"
if [[ $url == *"/token?"* ]]; then echo '{"token":"t"}'; else
  awk -v v="${url##*/}" '$1 == v {printf "%s", $3}' <<<"$RELEASES"
fi
STUB
chmod +x "${tmp}/bin/gh" "${tmp}/bin/curl"
old=2026-01-01T00:00:00Z
now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
git -C "$repo" worktree add -q --detach "${tmp}/c8" "$AFTER_1_23_1"

# expect_resolved NAME PATTERN RELEASES: a scheduled run succeeds and prints PATTERN.
expect_resolved() {
  if out=$(env -u GITHUB_OUTPUT PATH="${tmp}/bin:$PATH" CATALOG_DIR="${tmp}/c8" RELEASES="$3" "${here}/resolve.sh" 2>&1) &&
    grep -qE "$2" <<<"$out"; then pass "$1"; else
    fail "$1"
    echo "$out" | tail -15
  fi
}
broken="1.24.2 $old 404"
expect_resolved "skips a release whose chart never came" "^version=1.25.0$" "$broken"$'\n'"1.25.0 $old 200"
expect_resolved "says which release it skipped" "::warning::Skipped Radar 1.24.2" "$broken"$'\n'"1.25.0 $old 200"
expect_resolved "stops quietly when only skipped releases are left" "^proceed=false$" "$broken"
expect_resolved "waits for a new release's chart instead of moving on" "1.24.2 is not published yet" "1.24.2 $now 404"$'\n'"1.25.0 $now 200"
expect_fail "a GHCR error doesn't skip a release" "Could not check GHCR for chart .*:1.24.2" \
  env PATH="${tmp}/bin:$PATH" CATALOG_DIR="${tmp}/c8" RELEASES="1.24.2 $old 503"$'\n'"1.25.0 $old 200" "${here}/resolve.sh"
expect_fail "a manual run fails when the chart is missing" "1.24.2 is still missing" \
  env PATH="${tmp}/bin:$PATH" CATALOG_DIR="${tmp}/c8" RELEASES="$broken" REQUESTED_VERSION=1.24.2 STRICT=true "${here}/resolve.sh"
git -C "$repo" worktree remove --force "${tmp}/c8"

if [[ ${SKIP_NETWORK:-false} != "true" ]]; then
  echo "--- network: resolve.sh"
  # From the catalog as of 1.22.2: 1.23.1 was merged in #99, and no pull
  # request adds 1.23.0, so 1.23.0 is the oldest release still to propose.
  git -C "$repo" worktree add -q --detach "${tmp}/c6" "$AFTER_1_22_2"
  resolved=$(CATALOG_DIR="${tmp}/c6" "${here}/resolve.sh" 2>&1)
  git -C "$repo" worktree remove --force "${tmp}/c6"
  if grep -q "proceed=true" <<<"$resolved" && grep -q "version=1.23.0" <<<"$resolved" && grep -q "base=1.22.2" <<<"$resolved"; then
    pass "picks the oldest release not yet proposed"
  else
    fail "picks the oldest release not yet proposed"
    echo "$resolved"
  fi
  expect_fail "a manual run refuses a version the catalog already has" "not newer than" \
    env CATALOG_DIR="${tmp}/c2" REQUESTED_VERSION=1.23.1 STRICT=true "${here}/resolve.sh"
  expect_fail "a manual run refuses a prerelease" "not X.Y.Z" \
    env CATALOG_DIR="${tmp}/c2" REQUESTED_VERSION=1.18.4-rc.1 STRICT=true "${here}/resolve.sh"

fi

echo
if ((failures)); then
  echo "${failures} failed"
  exit 1
fi
echo "all passed"
