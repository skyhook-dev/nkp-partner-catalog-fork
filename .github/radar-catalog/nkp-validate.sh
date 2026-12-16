#!/usr/bin/env bash
# Runs Nutanix's catalog validator on the new version, with the nkp CLI
# version the catalog itself pins.
#
# Usage: nkp-validate.sh CATALOG_DIR VERSION OUT_FILE
# Env: NKP (default: download the pinned CLI) lets a local run use a wrapper.
set -euo pipefail
# shellcheck source-path=SCRIPTDIR source=lib.sh
source "$(dirname "$0")/lib.sh"

catalog_dir="${1:?catalog dir}"
version="${2:?version}"
out_file="${3:?output file}"

nkp_cmd="${NKP:-}"
if [[ -z $nkp_cmd ]]; then
  cli_version=$(sed -n 's/^NKP_CLI_VERSION := "\([^"]*\)".*/\1/p' "${catalog_dir}/just/tools.just")
  [[ -n $cli_version ]] || die "NKP_CLI_VERSION not found in just/tools.just"
  bin_dir=$(mktemp -d)
  curl -fsSL "https://downloads.d2iq.com/dkp/v${cli_version}/nkp_v${cli_version}_linux_amd64.tar.gz" |
    tar -xz -C "$bin_dir" nkp
  nkp_cmd="${bin_dir}/nkp"
fi

# shellcheck disable=SC2086 # NKP may be a command with arguments.
if ! $nkp_cmd validate catalog-repository --repo-dir="$catalog_dir" --apps "${APP_NAME}=${version}" 2>&1 | tee "$out_file"; then
  die "nkp validate catalog-repository failed for ${APP_NAME} ${version}"
fi
