#!/usr/bin/env bash
# Opens the catalog pull request for a validated Radar version. Generates the
# folder again from the same catalog commit (generation is plain text
# substitution, so it is the folder that was tested) and commits it as the bot.
#
# Env:
#   GH_TOKEN               bot account token (classic, public_repo); not needed for a dry run
#   VERSION BASE BASE_SHA  from resolve.sh
#   BODY_FILE              pull request description (pr-body.sh)
#   RUN_URL                link to this workflow run
#   DRAFT                  "true" opens the pull request as a draft
#   DRY_RUN                "true" writes the preview to PREVIEW_DIR and nothing to GitHub
#   PREVIEW_DIR            dry run: where to write the preview. Otherwise, if set,
#                          a preview from the dry run that the requests must match.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source-path=SCRIPTDIR source=lib.sh
source "${here}/lib.sh"

: "${VERSION:?}" "${BASE:?}" "${BASE_SHA:?}" "${BODY_FILE:?}" "${RUN_URL:?}"
DRAFT="${DRAFT:-false}"
DRY_RUN="${DRY_RUN:-false}"
PREVIEW_DIR="${PREVIEW_DIR:-}"
CATALOG_GIT_URL="${CATALOG_GIT_URL:-https://github.com/${CATALOG_REPO}.git}"
[[ $DRAFT == "true" || $DRAFT == "false" ]] || die "DRAFT must be true or false, not '${DRAFT}'"
if [[ $DRY_RUN == "true" ]]; then
  [[ -n $PREVIEW_DIR ]] || die "A dry run needs PREVIEW_DIR"
else
  : "${GH_TOKEN:?}"
fi
branch="radar-${VERSION}"
title=$(commit_title "$VERSION")
work=$(mktemp -d)
trap 'rm -rf "${work:?}"' EXIT

# The catalog at the validated commit, with full history so the push below
# carries every object our fork may be missing.
git clone -q --no-checkout "$CATALOG_GIT_URL" "${work}/catalog"
git -C "${work}/catalog" checkout -q "$BASE_SHA"
"${here}/generate.sh" "${work}/catalog" "$BASE" "$VERSION" >/dev/null
folder="${work}/catalog/${APP_PATH}/${VERSION}"
files=()
while IFS= read -r f; do files+=("$f"); done < <(cd "$folder" && find . -type f | sed 's|^\./||' | sort)

# The two GitHub requests, built in full before anything is sent.
# The catalog requires signed commits (CONTRIBUTING.md). Commits made through
# createCommitOnBranch are signed by GitHub.
mkdir -p "${work}/requests"
additions=$(cd "$folder" && for f in "${files[@]}"; do
  jq -n --arg path "${APP_PATH}/${VERSION}/${f}" --arg contents "$(base64 <"$f" | tr -d '\n')" '{path: $path, contents: $contents}'
done | jq -s .)
jq -n --arg repo "$FORK_REPO" --arg branch "$branch" --arg oid "$BASE_SHA" \
  --arg headline "$title" --arg body "$(commit_body "$VERSION" "$BASE" "$RUN_URL")" --argjson additions "$additions" \
  '{query: "mutation($input: CreateCommitOnBranchInput!) { createCommitOnBranch(input: $input) { commit { oid } } }",
    variables: {input: {branch: {repositoryNameWithOwner: $repo, branchName: $branch}, expectedHeadOid: $oid,
      message: {headline: $headline, body: $body}, fileChanges: {additions: $additions}}}}' >"${work}/requests/create-commit.json"
jq -n --arg title "$title" --arg head "${FORK_REPO%%/*}:${branch}" --rawfile body "$BODY_FILE" --argjson draft "$DRAFT" \
  '{title: $title, head: $head, base: "main", body: $body, draft: $draft}' >"${work}/requests/open-pull-request.json"

if [[ $DRY_RUN == "true" ]]; then
  mkdir -p "${PREVIEW_DIR}"
  cp -R "${work}/requests" "${PREVIEW_DIR}/"
  cp "$BODY_FILE" "${PREVIEW_DIR}/description.md"
  git -C "${work}/catalog" add -A -- "${APP_PATH}/${VERSION}"
  git -C "${work}/catalog" diff --cached --binary "$BASE_SHA" >"${PREVIEW_DIR}/changes.patch"
  file_list=$(printf -- '- %s\n' "${files[@]/#/${APP_PATH}/${VERSION}/}")
  cat >"${PREVIEW_DIR}/README.md" <<PREVIEW
# Pull request preview: Radar ${VERSION}

Nothing was pushed. A real run sends the two requests in \`requests/\` as they are.

| | |
| --- | --- |
| Pull request | into \`${CATALOG_REPO}\` \`main\`, from \`${FORK_REPO}\` branch \`${branch}\` |
| Draft | ${DRAFT} |
| Title | ${title} |
| Branch starts at | ${CATALOG_REPO}@${BASE_SHA} |
| Commit message | ${title} / $(commit_body "$VERSION" "$BASE" "$RUN_URL") |

Files added (${#files[@]}), in \`changes.patch\`:

${file_list}

The description is in \`description.md\`. To check the patch against the catalog:

\`\`\`
git checkout ${BASE_SHA} && git apply --check changes.patch
\`\`\`
PREVIEW
  echo "Dry run: wrote the pull request preview to ${PREVIEW_DIR}"
  exit 0
fi

# What gets sent must be what the dry run showed.
if [[ -n $PREVIEW_DIR ]]; then
  for r in create-commit.json open-pull-request.json; do
    cmp -s "${PREVIEW_DIR}/requests/${r}" "${work}/requests/${r}" ||
      die "requests/${r} differs from the preview this run wrote, so nothing was sent"
  done
fi

# The branch starts at the validated catalog commit. It belongs to the bot, so
# a leftover from an earlier run is replaced.
git -C "${work}/catalog" push -q --force \
  "https://x-access-token:${GH_TOKEN}@github.com/${FORK_REPO}.git" "${BASE_SHA}:refs/heads/${branch}"

commit=$(gh api graphql --input "${work}/requests/create-commit.json" --jq '.data.createCommitOnBranch.commit.oid')
[[ -n $commit ]] || die "GitHub returned no commit"
echo "Committed ${commit} to ${FORK_REPO}:${branch}"

url=$(gh api "repos/${CATALOG_REPO}/pulls" --input "${work}/requests/open-pull-request.json" --jq .html_url)
echo "Opened ${url}"
if [[ -n ${GITHUB_STEP_SUMMARY:-} ]]; then
  echo "### Catalog pull request: ${url}" >>"$GITHUB_STEP_SUMMARY"
fi
