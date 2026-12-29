#!/usr/bin/env bash
# Decides whether a Radar release should be proposed to the catalog, and from
# which existing catalog version it is generated.
#
# Env:
#   CATALOG_DIR        checkout of the upstream catalog's main branch
#   REQUESTED_VERSION  X.Y.Z to propose; empty means the latest stable release
#   STRICT             "true" for manual runs: every reason to stop is an error.
#                      Scheduled runs stop quietly when there is nothing to do.
#   GH_TOKEN           any token that can read public repositories
# Outputs: proceed, version, base, base_sha
set -euo pipefail
# shellcheck source-path=SCRIPTDIR source=lib.sh
source "$(dirname "$0")/lib.sh"

: "${CATALOG_DIR:?}"
STRICT="${STRICT:-false}"
# A chart still missing this long after its GitHub release means the chart
# publisher failed, not that it is still running.
CHART_GRACE_SECONDS="${CHART_GRACE_SECONDS:-21600}"

stop() {
  if [[ $STRICT == "true" ]]; then
    die "$1"
  fi
  note "$1"
  set_output proceed false
  exit 0
}

base=$(newest_catalog_version "$CATALOG_DIR")
[[ -n $base ]] || die "No Radar version found under ${APP_PATH}"

# Every catalog pull request that adds a Radar version, by anyone, from any
# branch: "<state> <version> <url>" per line.
radar_prs=$(gh pr list --repo "$CATALOG_REPO" --state all --limit 200 --search "Radar in:title" \
  --json state,url,files \
  --jq ".[] | .state as \$s | .url as \$u
        | [.files[].path | select(startswith(\"${APP_PATH}/\")) | split(\"/\")[2]] | unique[]
        | \"\(\$s) \(.) \(\$u)\"") || die "Could not list the catalog's pull requests"

# proposed VERSION: a pull request for VERSION is open, merged, or (on
# scheduled runs) was closed. A closed one is only re-proposed by hand.
proposed() {
  local states
  states=$(awk -v v="$1" '$2 == v {print $1}' <<<"$radar_prs")
  grep -qE 'OPEN|MERGED' <<<"$states" && return 0
  [[ $STRICT != "true" ]] && grep -q CLOSED <<<"$states"
}

# chart_overdue PUBLISHED_AT: too long since the release for its chart to still
# be on the way.
chart_overdue() {
  (($(seconds_since "$1") > CHART_GRACE_SECONDS))
}

if [[ -n ${REQUESTED_VERSION:-} ]]; then
  version="${REQUESTED_VERSION#v}"
elif [[ $STRICT == "true" ]]; then
  version=$(gh api "repos/${RADAR_REPO}/releases/latest" --jq '.tag_name') || die "Could not read Radar's latest release"
  version="${version#v}"
else
  # Each stable release newer than the catalog gets its pull request, oldest
  # first, one per run, so a release published between two runs isn't skipped.
  # A release whose chart never got published is passed over, so it doesn't
  # hold back the ones after it.
  releases=$(gh api --paginate "repos/${RADAR_REPO}/releases?per_page=100" \
    --jq '.[] | select(.draft == false and .prerelease == false) | "\(.tag_name | ltrimstr("v")) \(.published_at)"') ||
    die "Could not list Radar releases"
  version=""
  while read -r candidate published; do
    if ! is_semver "$candidate" || ! semver_gt "$candidate" "$base"; then continue; fi
    proposed "$candidate" && continue
    chart=$(chart_state "$candidate") || die "Could not check GHCR for chart ${CHART_REF}:${candidate}"
    if [[ $chart == "missing" ]] && chart_overdue "$published"; then
      warn "Skipped Radar ${candidate}: its chart is still missing $(hours_since "$published")h after the release. Check the skyhook-io/helm-charts release run."
      continue
    fi
    version="$candidate"
    break
  done < <(sort -V <<<"$releases")
  [[ -n $version ]] || stop "No Radar release newer than ${base} is left to propose"
fi
is_semver "$version" || die "Radar version '${version}' is not X.Y.Z"

release=$(gh api "repos/${RADAR_REPO}/releases/tags/v${version}" \
  --jq '{draft, prerelease, published_at}') || die "Radar v${version} has no GitHub release"
[[ "$(jq -r .draft <<<"$release")" == "false" ]] || die "Radar v${version} is a draft release"
[[ "$(jq -r .prerelease <<<"$release")" == "false" ]] || die "Radar v${version} is a prerelease"

if ! semver_gt "$version" "$base"; then
  stop "Radar ${version} is not newer than ${base}, the newest version in the catalog"
fi
if [[ "$(major_of "$version")" != "$(major_of "$base")" ]]; then
  die "Radar ${version} is a new major version. Add it by hand: a major can change what the catalog configuration needs."
fi
if proposed "$version"; then
  stop "Radar ${version} is already proposed: $(awk -v v="$version" '$2 == v {print $1, $3}' <<<"$radar_prs" | paste -sd' ' -)"
fi

# The chart reaches GHCR some minutes after the GitHub release.
chart=$(chart_state "$version") || die "Could not check GHCR for chart ${CHART_REF}:${version}"
if [[ $chart == "missing" ]]; then
  published=$(jq -r .published_at <<<"$release")
  if chart_overdue "$published"; then
    die "Chart ${CHART_REF}:${version} is still missing $(hours_since "$published")h after the release. Check the skyhook-io/helm-charts release run."
  fi
  stop "Chart ${CHART_REF}:${version} is not published yet; the next run retries"
fi

base_sha=$(git -C "$CATALOG_DIR" rev-parse HEAD) || die "${CATALOG_DIR} is not a git checkout"

set_output proceed true
set_output version "$version"
set_output base "$base"
set_output base_sha "$base_sha"
