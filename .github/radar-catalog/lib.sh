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

warn() {
  echo "::warning::$*"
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

# chart_state VERSION: prints "published" or "missing" for the Radar chart on
# GHCR (anonymous read). Fails when GHCR gives any other answer.
chart_state() {
  local token status
  token=$(curl -fsSL "https://ghcr.io/token?scope=repository:${CHART_IMAGE#ghcr.io/}:pull" | jq -r .token) || return 1
  status=$(curl -sSI -o /dev/null -w '%{http_code}' -H "Authorization: Bearer ${token}" \
    -H "Accept: application/vnd.oci.image.manifest.v1+json" \
    "https://ghcr.io/v2/${CHART_IMAGE#ghcr.io/}/manifests/$1") || return 1
  case "$status" in
    200) echo published ;;
    404) echo missing ;;
    *)
      echo "GHCR answered ${status} for ${CHART_REF}:$1" >&2
      return 1
      ;;
  esac
}

# seconds_since and hours_since TIMESTAMP (2026-01-31T12:00:00Z).
seconds_since() {
  echo $(($(date -u +%s) - $(date -u -d "$1" +%s 2>/dev/null || date -u -j -f '%Y-%m-%dT%H:%M:%SZ' "$1" +%s)))
}
hours_since() {
  echo $(($(seconds_since "$1") / 3600))
}

# The commit title and body, shared by the gitlint check and the publisher.
commit_title() {
  echo "feat(catalog): add Radar $1"
}
commit_body() { # VERSION BASE RUN_URL
  echo "Generated from Radar $2 by $3"
}
