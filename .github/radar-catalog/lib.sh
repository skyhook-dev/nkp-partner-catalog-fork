#!/usr/bin/env bash
# Shared settings and helpers for the Radar catalog scripts. Sourced, not run.
# shellcheck disable=SC2034 # the variables are used by the scripts that source this file

RADAR_REPO="${RADAR_REPO:-skyhook-io/radar}"
CATALOG_REPO="${CATALOG_REPO:-nutanix-cloud-native/nkp-partner-catalog}"
FORK_REPO="${FORK_REPO:-skyhook-dev/nkp-partner-catalog-fork}"
APP_NAME="radar"
APP_PATH="applications/${APP_NAME}"
CHART_REF="oci://ghcr.io/skyhook-io/charts/radar"
CHART_IMAGE="${CHART_REF#oci://}"

SEMVER_RE='^[0-9]+\.[0-9]+\.[0-9]+$'

die() {
  echo "::error::$*" >&2
  exit 1
}

note() {
  echo "::notice::$*"
}

# is_semver VERSION: strict X.Y.Z, no prerelease or build suffix.
is_semver() {
  [[ $1 =~ $SEMVER_RE ]]
}

# semver_gt A B: true when A is a higher version than B.
semver_gt() {
  [[ $1 != "$2" ]] && [[ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -1)" == "$1" ]]
}

major_of() {
  echo "${1%%.*}"
}

# catalog_versions CATALOG_DIR: Radar versions in the catalog, lowest first.
catalog_versions() {
  find "$1/${APP_PATH}" -mindepth 1 -maxdepth 1 -type d -exec basename {} \; |
    grep -E "$SEMVER_RE" | sort -V
}

# newest_catalog_version CATALOG_DIR
newest_catalog_version() {
  catalog_versions "$1" | tail -1
}

# set_output NAME VALUE: a step output in Actions, a plain line elsewhere.
set_output() {
  if [[ -n ${GITHUB_OUTPUT:-} ]]; then
    echo "$1=$2" >>"$GITHUB_OUTPUT"
  fi
  echo "$1=$2"
}

# chart_published VERSION: the Radar chart VERSION is on GHCR (anonymous read).
chart_published() {
  local token
  token=$(curl -fsSL "https://ghcr.io/token?scope=repository:${CHART_IMAGE#ghcr.io/}:pull" | jq -r .token) || return 1
  curl -fsSI -o /dev/null -H "Authorization: Bearer ${token}" \
    -H "Accept: application/vnd.oci.image.manifest.v1+json" \
    "https://ghcr.io/v2/${CHART_IMAGE#ghcr.io/}/manifests/$1"
}

# The commit title and body, shared by the gitlint check and the publisher.
commit_title() {
  echo "feat(catalog): add Radar $1"
}
commit_body() { # VERSION BASE RUN_URL
  echo "Generated from Radar $2 by $3"
}
