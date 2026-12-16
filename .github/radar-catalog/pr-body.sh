#!/usr/bin/env bash
# Writes the pull request description.
#
# Usage: pr-body.sh VERSION BASE NKP_VALIDATE_OUTPUT RUN_URL OUT_FILE
set -euo pipefail
# shellcheck source-path=SCRIPTDIR source=lib.sh
source "$(dirname "$0")/lib.sh"

version="${1:?version}"
base="${2:?base}"
validate_out="${3:?nkp validate output}"
run_url="${4:?run url}"
out="${5:?output file}"

table=$(sed -n '/^APP /,/passed validation/p' "$validate_out")
[[ -n $table ]] || die "No validation table in ${validate_out}"
grep -qE "^${APP_NAME} +${version//./\\.} " <<<"$table" ||
  die "The validation table doesn't list ${APP_NAME} ${version}"

# Follows the catalog's .github/pull_request_template.md.
cat >"$out" <<EOF
<!--
 Copyright 2025 Nutanix. All rights reserved.
 SPDX-License-Identifier: Apache-2.0
 -->

**Which issue(s) does this PR fix?**:

N/A, new application version.

---

Adds Radar ${version}. The files are the same as Radar ${base}'s, with only the version changed.

Tests, run in ${run_url}:

- \`nkp validate catalog-repository --apps ${APP_NAME}=${version}\`: passed.
- The catalog's Radar install and upgrade tests on kind: passed, upgrading from ${base}.
- Built with the variables NKP 2.18 and NKP 2.19 set: no empty or null values.

\`\`\`
${table}
\`\`\`
EOF
echo "Wrote ${out}"
