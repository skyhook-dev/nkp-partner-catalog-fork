# Radar catalog pull requests

`.github/workflows/radar-catalog-pr.yml` proposes each stable Radar release to the
NKP partner catalog (`nutanix-cloud-native/nkp-partner-catalog`). For every
release it opens one pull request that adds `applications/radar/<version>/`,
copied from the newest Radar version already in the catalog with only the
version changed.

The workflow never changes the configuration. A change to what the catalog
installs (values, metadata.yaml text) goes in as a normal pull request on the
catalog. Once it merges, the next release carries it forward. Until then,
propose any release that needs it by hand, and the workflow skips that version.

## When it runs

- **Every hour**, once the repository variable `RADAR_CATALOG_SCHEDULE` is `true`.
  It picks the oldest stable Radar release that is newer than the catalog's
  newest and has no pull request yet (open, merged, or closed), from anyone.
  One release per run. It waits while the chart isn't on GHCR yet. If the chart
  is still missing 6 hours after the release, it skips that release with a
  warning on the run and moves on to the next one.
- **By hand** (Actions > Radar catalog PR > Run workflow), for a given version,
  or the latest if left empty. A manual run may re-propose a version whose pull
  request was closed. It fails if the version's chart is missing.

It skips prereleases, drafts, and versions not newer than the catalog's newest.
A new major version fails the run: add that one by hand.

## What it checks

The checks run before anything is pushed, without the bot token. Any failure
stops the run.

| Check | Script |
| --- | --- |
| The new folder equals the base folder except for the version, and every version field agrees. | `generate.sh` |
| Built with the variables NKP 2.18 and NKP 2.19 set, nothing comes out empty or null. (Radar 1.22.2 broke on NKP 2.18 this way.) | `check_substitution.py` |
| `nkp validate catalog-repository`, with the nkp CLI version the catalog pins. | `nkp-validate.sh` |
| The catalog's own Radar install and upgrade tests on kind. Refuses to run if the tests would upgrade between other folders: they order folders as text, so 1.23.10 sorts before 1.23.9. | `apptest.sh` |

Every run that gets this far uploads `pull-request-preview-<version>`, and the
run summary shows the same thing. It holds what the pull request would be:

- `README.md`: target repository and branch, title, draft or not, commit
  message, the files added.
- `description.md`: the pull request description.
- `changes.patch`: the new folder as a patch on the catalog commit the branch
  starts from. `git apply --check changes.patch` on that commit checks it.
- `requests/`: the two GitHub requests, as they will be sent (the commit with
  its files, and the pull request).

Run it by hand with **dry run** checked to get only the preview: nothing is
pushed and the bot token isn't used.

The `publish` job holds the bot token. It generates the folder again from the
same catalog commit, builds both requests and refuses if either differs from
the preview. Then it commits through GitHub's `createCommitOnBranch`, so the
commit is signed, as the catalog requires, and opens the pull request.

Not covered: a real NKP cluster. NKP sign-in, the dashboard Launch button and
Radar Cloud enrollment are not exercised.

## Setup (once)

1. **Bot account.** A GitHub user (a machine user, like nginx-bot for NGINX)
   with write access to this fork, and a classic personal access token with
   the `public_repo` scope. Fine-grained tokens can't open pull requests on
   another organization's repository.
2. **Environment `radar-catalog`** in this repository, holding the secret
   `RADAR_CATALOG_BOT_TOKEN`. Add required reviewers to the environment to
   approve each publish by hand.
3. **Variables** (optional):
   - `RADAR_CATALOG_SCHEDULE=true` turns on the hourly run.
   - `RADAR_CATALOG_DRAFT=true` makes scheduled runs open draft pull
     requests. By default they open ready for review.
4. **Default branch.** These files live alone on the branch
   `radar-catalog-bot`, which is this fork's default branch: GitHub runs
   scheduled workflows and shows "Run workflow" only from the default branch.
   The fork's `main` stays a plain copy of the catalog's. Syncing it starts the
   catalog's own workflows there; turn those off in the fork's Actions settings
   if they get in the way.

## Running it locally

```bash
# Tests (needs python3 with PyYAML, kustomize, yq, gh)
.github/radar-catalog/tests/selftest.sh "$PWD"
```

`NKP` can name a wrapper command for `nkp-validate.sh`, for example to run the
linux nkp CLI in a container on macOS. `publish.sh` with `DRY_RUN=true
PREVIEW_DIR=<dir>` writes the preview instead of sending anything.
