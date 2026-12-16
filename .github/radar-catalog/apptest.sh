#!/usr/bin/env bash
# Runs the catalog's own Radar install and upgrade tests on kind.
#
# Usage: apptest.sh CATALOG_DIR BASE VERSION LOG_DIR
set -euo pipefail
# shellcheck source-path=SCRIPTDIR source=lib.sh
source "$(dirname "$0")/lib.sh"

catalog_dir="${1:?catalog dir}"
base="${2:?base}"
version="${3:?version}"
log_dir="${4:?log dir}"
mkdir -p "$log_dir"
log="${log_dir}/apptest.log"

# The harness installs the second-to-last folder and upgrades to the last one,
# in byte order rather than version order (apptests/catalog/app.go). Make sure
# that means BASE -> VERSION, or the upgrade test would test something else.
last_two=$(find "${catalog_dir}/${APP_PATH}" -mindepth 1 -maxdepth 1 -type d -exec basename {} \; | LC_ALL=C sort | tail -2 | paste -sd' ' -)
[[ $last_two == "${base} ${version}" ]] ||
  die "The catalog tests would upgrade ${last_two/ / -> }, not ${base} -> ${version}, because they order folders as text. Propose this version by hand."

expected_specs=$(grep -cE '^\s*It\(' "${catalog_dir}/apptests/suites/radar_test.go")

# The harness's upgrade test deletes the cluster the install test left up, so
# it needs SKIP_CLUSTER_TEARDOWN set (as the catalog's own CI runs it). The
# last cluster is ours to delete.
trap 'kind delete cluster --name kommanderapptest >/dev/null 2>&1 || true' EXIT

echo "Running the catalog's Radar tests: install ${version}, upgrade ${base} -> ${version}"
(
  cd "${catalog_dir}/apptests"
  SKIP_CLUSTER_TEARDOWN=true go test ./suites/ -v -timeout=40m -count=1 --ginkgo.v --ginkgo.no-color \
    --ginkgo.label-filter="radar" -app-version="$version"
) >"$log" 2>&1 || {
  tail -60 "$log"
  die "The catalog's Radar tests failed (log: ${log})"
}
grep -q "skipping upgrade test" "$log" && die "The upgrade test was skipped"
grep -qE "Ran ${expected_specs} of [0-9]+ Specs" "$log" ||
  die "Expected ${expected_specs} Radar specs to run: $(grep -E 'Ran [0-9]+ of' "$log")"
grep -qE "${expected_specs} Passed \| 0 Failed" "$log" ||
  die "Not every Radar spec passed: $(grep -E 'Passed \|' "$log")"
echo "Catalog tests passed: ${expected_specs} specs"
