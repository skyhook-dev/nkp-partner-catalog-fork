#!/usr/bin/env bash
# Writes applications/radar/VERSION as a copy of applications/radar/BASE with
# only the Radar version changed, then checks the result.
#
# Usage: generate.sh CATALOG_DIR BASE VERSION [OUT_DIR]
# OUT_DIR defaults to CATALOG_DIR/applications/radar/VERSION.
set -euo pipefail
# shellcheck source-path=SCRIPTDIR source=lib.sh
source "$(dirname "$0")/lib.sh"

catalog_dir="${1:?catalog dir}"
base="${2:?base version}"
version="${3:?new version}"
out="${4:-${catalog_dir}/${APP_PATH}/${version}}"
src="${catalog_dir}/${APP_PATH}/${base}"

is_semver "$base" || die "Base version '${base}' is not X.Y.Z"
is_semver "$version" || die "Version '${version}' is not X.Y.Z"
[[ -d $src ]] || die "No catalog folder ${APP_PATH}/${base}"
[[ ! -e $out ]] || die "${out} already exists"

mkdir -p "$(dirname "$out")"
cp -R "$src" "$out"

# The places a version appears in a Radar catalog folder. Kept explicit so an
# unrelated number that happens to equal the version (a Kubernetes version in
# .bloodhound.yml, say) is never touched.
export BASE="$base" VERSION="$version"
# shellcheck disable=SC2016 # Perl code, expanded by Perl
find "$out" -type f -name '*.yaml' -print0 | xargs -0 perl -pi -e '
  my ($b, $v) = (quotemeta $ENV{BASE}, $ENV{VERSION});
  s/-${b}-(chart|defaults)\b/-$v-$1/g;   # OCIRepository and ConfigMap names
  s{/blob/v${b}/}{/blob/v$v/}g;           # links to this version of the chart values
  s/^(\s*tag:\s*)${b}(\s*)$/$1$v$2/;      # OCIRepository tag
  s/^(\s*version:\s*)${b}(\s*)$/$1$v$2/;  # dashboard ConfigMap version
'

# --- checks --------------------------------------------------------------
hr="${out}/helmrelease/helmrelease.yaml"
oci_q='select(.kind == "OCIRepository")'
release_q='select(.kind == "HelmRelease")'

expect() {
  [[ $2 == "$3" ]] || die "${1}: expected '${3}', found '${2}'"
}

expect "OCIRepository tag" "$(yq "${oci_q} | .spec.ref.tag" "$hr")" "$version"
expect "OCIRepository url" "$(yq "${oci_q} | .spec.url" "$hr")" "$CHART_REF"
chart_name=$(yq "${oci_q} | .metadata.name" "$hr")
expect "OCIRepository name" "$chart_name" "\${releaseName}-${version}-chart"
expect "HelmRelease chartRef" "$(yq "${release_q} | .spec.chartRef.name" "$hr")" "$chart_name"
defaults_name=$(yq '.metadata.name' "${out}/helmrelease/cm.yaml")
expect "defaults ConfigMap name" "$defaults_name" "\${releaseName}-${version}-defaults"
expect "HelmRelease valuesFrom" "$(yq "${release_q} | .spec.valuesFrom[0].name" "$hr")" "$defaults_name"
if [[ -f "${out}/helmrelease/dashboard-cm.yaml" ]]; then
  expect "dashboard version" "$(yq '.data.version' "${out}/helmrelease/dashboard-cm.yaml")" "$version"
fi

# Every link to the chart values points at this version.
while IFS= read -r link; do
  expect "values link" "$link" "https://github.com/${RADAR_REPO}/blob/v${version}/deploy/helm/radar/values.yaml"
done < <(grep -rhoE "https://github.com/${RADAR_REPO}/blob/[^ )\"]+" "$out" | sort -u)

# A version-bearing field this script doesn't know about fails here, rather
# than shipping the base version under the new one.
# shellcheck disable=SC2016 # Perl code, expanded by Perl
leftover=$(find "$out" -type f -name '*.yaml' -print0 |
  xargs -0 perl -ne 'my $b = quotemeta $ENV{BASE}; print "$ARGV:$.: $_" if /(?<![0-9.])$b(?![0-9])/; close ARGV if eof')
[[ -z $leftover ]] || die "Base version ${base} is still in the new folder:
${leftover}"

# Same files, and each file differs from the base only by the version.
file_list_diff=$(diff <(cd "$src" && find . -type f | sort) <(cd "$out" && find . -type f | sort) || true)
[[ -z $file_list_diff ]] || die "File list differs from ${base}:
${file_list_diff}"
while IFS= read -r -d '' file; do
  rel="${file#"$out"/}"
  if [[ $rel != *.yaml ]]; then
    cmp -s "$src/$rel" "$file" || die "${rel} changed, but only YAML files carry the version"
    continue
  fi
  extra=$(diff <(perl -pe 's/\Q$ENV{BASE}\E/@VERSION@/g' "$src/$rel") \
    <(perl -pe 's/\Q$ENV{VERSION}\E/@VERSION@/g' "$file") || true)
  [[ -z $extra ]] || die "${rel} changed beyond the version:
${extra}"
done < <(find "$out" -type f -print0)

echo "Generated ${APP_PATH}/${version} from ${base}:"
diff -ru "$src" "$out" | grep -E '^[-+][^-+]' || true
