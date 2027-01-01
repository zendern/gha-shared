# gha-shared

[![ci](https://github.com/zendern/gha-shared/actions/workflows/ci.yml/badge.svg)](https://github.com/zendern/gha-shared/actions/workflows/ci.yml)
[![GitHub Actions](https://img.shields.io/badge/GitHub_Actions-2088FF?logo=githubactions&logoColor=white)](https://docs.github.com/actions) [![prek](https://img.shields.io/badge/prek-enabled-DE611A?logo=precommit&logoColor=white)](https://github.com/j178/prek) [![Renovate](https://img.shields.io/badge/Renovate-enabled-1A1F6C?logo=renovate&logoColor=white)](https://docs.renovatebot.com)

Composite GitHub Actions and a Renovate preset shared across zendern's
repositories and maybe others if you like the setup.

## Contents

- [GitHub Actions](#github-actions)
  - [`setup` and `checks`](#setup-and-checks): the start of every CI job
  - [Caches](#caches): saved on main only, restored everywhere
  - [`tree-check`](#tree-check): skip re-testing a merge that main already holds
  - [`go-private-modules`](#go-private-modules): let `go` fetch private modules
  - [`pulumi-preview`](#pulumi-preview): post `pulumi preview` on the PR
  - [`require-ci`](#require-ci): deploy only a commit CI passed
- [Renovate presets](#renovate-presets): `github>zendern/gha-shared`
- [Versioning](#versioning)
- [Development](#development)

## GitHub Actions

Composite actions, called as `zendern/gha-shared/<action>@<tag>`. Each caller's
workflow lockfile pins the tag and every action inside it to a commit (see
[Versioning](#versioning)).

### `setup` and `checks`

The common start of every CI job. Each repo pins prek in its `mise.toml` under `[tools]`, and the `checks` action reads it from there, so CI runs the same version as `mise run check` does locally:

```toml
[tools]
prek = "0.5.10"
```

```yaml
jobs:
  checks:
    runs-on: ubuntu-26.04-arm
    timeout-minutes: 10
    permissions:
      contents: read
    steps:
      - uses: zendern/gha-shared/setup@v2.1.0
        with:
          go-version-file: go.mod # omit in a repo without Go
      - uses: zendern/gha-shared/checks@v2.1.0
```

`setup` checks out the repository (`persist-credentials: false`; inputs `ref`
and `fetch-depth`), installs mise (jdx/mise-action, at the mise version pinned in
`setup/action.yml`), and installs the tools in `mise.toml`. With `go-version-file`
it also restores the Go build and module caches and the `./bin` cache that mise
tasks' `go install` builds write into (see [Caches](#caches)). mise installs Go,
so `mise.toml` must then pin an exact version (`go = "1.26.6"`), at least the one
`go.mod` asks for: `setup` sets `GOTOOLCHAIN=local`, so Go fails rather than
download a newer one.
`go-cache-dependency-path` (one glob per line) covers modules outside the
repository root. Caches are keyed per job, so jobs that build different tools
keep separate ones.

`checks` restores the prek hook cache, runs every prek hook at the version pinned in `mise.toml` under `[tools]`, then
`prek run --hook-stage manual gh-actions-lock-verify --all-files`, which checks
`.github/workflows/actions.lock` against GitHub. The verify step runs even when
a hook fails, so one run reports both. A repo using `checks` therefore needs:

- a lockfile: generate it with `gh actions-lock` after editing any `uses:` line;
- both lockfile hooks from
  [zendern/pre-commit-hooks](https://github.com/zendern/pre-commit-hooks#workflow-lockfile-gh-actions-lock)
  in its shared hooks block. `gh-actions-lock-verify` is the one CI runs, and
  the step fails if it isn't configured, so the check can't be skipped
  silently:

  ```yaml
      hooks:
        - id: gh-actions-lock-verify-local # offline, on every commit
        - id: gh-actions-lock-verify       # manual stage, run by checks
  ```

Steps inside both actions use version tags. The caller's lockfile pins them as
transitive dependencies; a caller without one runs them by tag. zizmor can't
see a lockfile, so each of those `uses:` lines carries
`# zizmor: ignore[unpinned-uses]`. That covers only steps this repo's own CI
reaches through `$/`, which `ci.yml`'s lockfile pins. A new action, or one no
workflow here calls, is still flagged until it is dogfooded and locked.
`gh actions-lock` keeps the comment when it relocks, including after a tag
bump. If a bump ever drops it, the arbitre hook (which reads zizmor's ignore
comments) fails the PR, so it can't go unnoticed.

The gate job (`workflow-summary`) stays in each repo:
it lists the repo's own jobs in `needs:`, which an action can't do.

### Caches

`setup` and `checks` save their caches only from a run on the default branch
(a push, or a scheduled run), and every other run only restores them. A cache
a pull request saves is visible to that pull request alone, while every pull
request can restore the default branch's. GitHub caps a repository at 10 GB
and evicts the oldest caches first, so throwaway PR caches would push out the
ones that matter. The cache paths are the defaults on GitHub's Linux runners.

| Cache | Key | Fallback on a miss |
| --- | --- | --- |
| Go build and module (`setup`) | `gha-shared-go-<os>-<arch>-go<version>-<job>-<go.sum hash>` | newest for the same job, then for the same Go version |
| `./bin` tools (`setup`) | `gha-shared-tools-<job>-<os>-<arch>-go<version>-<go-version-file + mise.toml hash>` | none |
| prek hooks (`checks`) | `gha-shared-prek-<os>-<arch>-<prek version>-<config hash>` | newest for the same prek version; `prek cache gc` trims it before a save |

The Go fallback is what makes a dependency bump cheap: Go looks up each
compiled package by its content, so a cache built against older dependencies
recompiles only the packages that changed. A new Go version starts cold, which
also stops the module cache from piling up old versions.

Go deletes build cache entries unused for 5 days, and a restored cache keeps its
original dates, so `setup` tells Go to skip that cleanup. Without this, a repo
whose `go.sum` stays the same for 5 days recompiles everything in every job. A
run that is about to save a new cache still cleans up first.

So CI has to run on the default branch for pull requests to have anything to
restore. A repo whose CI runs on `push` to main gets that for free. A repo
that runs CI on pull requests only should run [`tree-check`](#tree-check) on
push to main with `before-sha`, which re-runs CI exactly when main's caches
need refreshing.

### `go-private-modules`

For a job whose `go` commands (tests, builds, `pulumi preview`/`up`) import a
private module, such as `zendern/pulumi-common`. It mints a read-only GitHub App
installation token for the listed repositories, points git at it for the
owner's URLs, and sets `GOPRIVATE` with `go env -w`, so Go must already be
set up:

```yaml
      - uses: zendern/gha-shared/setup@v3.1.0
        with:
          go-version-file: infra/go.mod
      - uses: zendern/gha-shared/go-private-modules@v3.1.0
        with:
          app-id: ${{ secrets.ZENDERN_READ_ONLY_APP_ID }}
          private-key: ${{ secrets.ZENDERN_READ_ONLY_PRIVATE_KEY }}
          repositories: pulumi-common
      - name: go test (infra)
        working-directory: infra
        run: go test ./...
```

Go tests run in a `go-test` job in parallel with the prek job, never inside
`pulumi preview` or deploy (see `zendern/go-lang-project-template`).

### `pulumi-preview`

Runs `pulumi preview` with a full diff and posts it as a PR comment that later
runs edit in place. Everything the program needs comes first: the language
setup, AWS credentials, and any build whose output it reads.

```yaml
jobs:
  preview:
    runs-on: ubuntu-26.04-arm
    timeout-minutes: 20
    permissions:
      id-token: write
      contents: read
      pull-requests: write
    steps:
      - uses: zendern/gha-shared/setup@<tag>
        with:
          go-version-file: infra/go.mod
      - uses: aws-actions/configure-aws-credentials@<tag>
        with:
          role-to-assume: <read-only preview role>
          aws-region: us-east-2
      - uses: zendern/gha-shared/pulumi-preview@<tag>
        with:
          passphrase: ${{ secrets.PULUMI_CONFIG_PASSPHRASE }}
```

| Input | Default | |
| --- | --- | --- |
| `passphrase` | | The stack's `PULUMI_CONFIG_PASSPHRASE`. Required. |
| `work-dir` | `infra` | The Pulumi project's directory. |
| `stack-name` | `prod` | The stack to preview, as a bare name (no `organization/project/`). |
| `pulumi-version` | | CLI version to install; empty uses `pulumi/actions`' default. |
| `comment-on-summary` | `false` | Also write the preview to the job summary. |
| `github-token` | `github.token` | Needs `pull-requests:write`. |

`Pulumi.yaml` must set an `s3://` `backend.url`, with `url:` on its own line under
`backend:`; the action looks there for the stack's state, in Pulumi's
project-scoped layout (`.pulumi/stacks/<project>/<stack>.json`). A stack with no state yet would need a state write, which a
read-only role can't do, so it is previewed against a throwaway local backend
and every resource shows as a create. The `new` output is `true` then.

The diff prints property values in the comment. Pulumi masks only the values
marked secret, so mark anything that should not be readable on the PR.

### `require-ci`

Fails unless a workflow passed for a commit. Put it in a guard job in front of
a manual (`workflow_dispatch`) deploy, so only a commit that CI already passed
can be deployed:

```yaml
on:
  workflow_dispatch:

permissions: {}

jobs:
  guard:
    runs-on: ubuntu-26.04-arm
    timeout-minutes: 5
    permissions:
      actions: read
    steps:
      - uses: zendern/gha-shared/require-ci@<tag>

  deploy:
    needs: guard
    runs-on: ubuntu-26.04-arm
    timeout-minutes: 20
    steps:
      - run: echo "deploy ${{ github.sha }}"
```

It reads the most recent run of `workflow` (default `ci.yml`) for `sha`
(default `github.sha`, the commit the dispatch ran on). That run must have
completed with `success`; a later failed re-run outweighs an earlier pass. With
`check-name` (default `workflow-summary`) set, the job of that name in the run
must have succeeded too, since a run can conclude `success` with its gate
skipped. Set `check-name: ""` to check the run's conclusion alone.

| Input | Default | |
| --- | --- | --- |
| `sha` | `github.sha` | The commit that must have passed. |
| `workflow` | `ci.yml` | The workflow's file name in `.github/workflows`, or its id. |
| `check-name` | `workflow-summary` | A job in the run that must have succeeded; empty skips it. |
| `repository` | `github.repository` | Where the workflow runs. |
| `token` | `github.token` | Needs `actions:read`. |

It sets `run-id` and `run-url` to the run that passed. It needs no checkout.

A deploy workflow that CI also calls (`workflow_call`) after its own checks can
skip the guard there, since the checks just ran:

```yaml
  guard:
    if: ${{ github.event_name == 'workflow_dispatch' }}
    # ...
  deploy:
    needs: guard
    # Runs when guard passed, or was skipped because CI called this workflow.
    if: ${{ !failure() && !cancelled() }}
```

### `tree-check`

Decides whether a commit that landed on main needs CI run on it. CI runs on
pull requests; a workflow on push to main uses this to skip the re-run when
main already holds exactly the tested content and its caches are current:

```yaml
on:
  push:
    branches: [main]

jobs:
  tree-check:
    runs-on: ubuntu-26.04-arm
    permissions:
      contents: read
      checks: read
      actions: read # list main's caches
      pull-requests: read # find the PR merged as merge-sha (no head-sha given)
    outputs:
      tested: ${{ steps.tree.outputs.tested }}
      run-checks: ${{ steps.tree.outputs.run-checks }}
    steps:
      - id: tree
        uses: zendern/gha-shared/tree-check@<tag>
        with:
          merge-sha: ${{ github.sha }}
          before-sha: ${{ github.event.before }}

  test:
    needs: tree-check
    if: ${{ needs.tree-check.outputs.run-checks == 'true' }}
    uses: ./.github/workflows/ci.yml
    with:
      ref: ${{ github.sha }}
```

`tested` is `true` only when the commit's tree equals the head tree of the
merged PR it came from **and** the most recent gate check (`check-name`,
default `workflow-summary`) on that head succeeded. An earlier success doesn't
count once a later re-run failed, and a check still in progress doesn't count
yet. Point `check-name` at an all-green gate job, not at a whole-run
conclusion: a run whose jobs were all skipped (draft PRs, title edits) still
concludes `success`. A commit no merged PR produced (a direct push) is
untested.

`run-checks` is `true` when the commit is untested, or, with `before-sha`, when
the push changed a file the shared [caches](#caches) are keyed on
(go.sum, go.mod, go.work, Taskfile.yml, mise.toml, mise.lock, the prek configs, and
`.github/workflows/actions.lock`, which changes when a gha-shared bump moves
the mise version the tool cache is keyed on) or
main has no `gha-shared-` caches left, for example after GitHub evicted them.
Running CI on main then re-saves them. A merge that changes none of those
files bills only `tree-check`.

Run on push, not on `pull_request: closed`: a run started by a pull_request
event saves caches under the PR's ref, where no other PR can restore them. The
`pull_request: closed` form still works (pass `head-sha` and leave out
`before-sha`; `run-checks` is then the inverse of `tested`), but it never
refreshes main's caches.

A gate that must hold for a release should require `checks` to succeed, or to
be skipped with `tested == 'true'`, so a failed cache-refresh run blocks it.

The whole merged workflow can't be shared as a reusable workflow, because the
re-test has to call each repository's own CI workflow and `uses:` must be a
static path.

## Renovate presets

The Renovate app must have access to this repository to read them.

`github>zendern/gha-shared` (`default.json`) is the whole shared behaviour, so
every repo updates the same way. A repo's `renovate.json` extends it and adds
only its own custom managers, groups and host rules:

- `config:best-practices` (without `:pinDevDependencies`), a 7-day
  `minimumReleaseAge` and `internalChecksFilter: strict`. Best-practices pins
  docker images and `uses:` lines to digests and adds weekly lockfile
  maintenance.
- The same 7 days passed to npm, pnpm, Yarn, Cargo and Poetry themselves
  (`minimumReleaseAgePackageManagerSync`, experimental), so transitive deps in
  a lockfile wait too. Best-practices' `security:minimumReleaseAgeNpm` would
  drop npm to 3 days; a packageRule puts it back to 7.
- Vulnerability fix PRs from GitHub's Dependabot alerts and from osv.dev
  (`osvVulnerabilityAlerts`, experimental, direct deps only), labelled
  `security`. They skip the schedule, the release-age wait and Dashboard
  approval, but still open as drafts.
- An OpenSSF Scorecard badge on PRs, and indirect go.mod deps updated only for
  vulnerabilities (`security:gomodIndirectSecurityUpdates`).
- A weekly schedule, with no updates to existing PRs outside it
  (`updateNotScheduled: false`).
- Every PR opened as a draft (`draftPR: true`). CI that skips draft PRs then
  runs only once someone marks the PR ready for review, so a Renovate PR costs
  no CI minutes until it is looked at. Renovate applies this when it opens a
  PR; existing PRs keep their state.
- A `renovate` label on every PR, plus `major` on major updates, for filtering
  (`is:pr label:renovate`). A repo adds its own with `addLabels` in a
  packageRule.
- The `pre-commit` manager, so prek hook revs are bumped.
- Renovate's built-in mise manager bumps the `[tools]` pins in each repo's `mise.toml`. A custom manager bumps the `MISE_VERSION` pin in this repo's `action.yml` files, which no built-in manager reads; it works through a `# renovate:` comment above the pin. A repo that defines its own copy of that manager should drop it, or each pin gets two PRs.
- Nothing extra for workflow lockfiles: once `.github/workflows/actions.lock`
  exists, the github-actions manager regenerates it on every action update
  (experimental in Renovate).
- GHCR images allowed through the release-age check, since GHCR returns no
  timestamps.
- All GitHub Actions updates grouped into one PR, and all docker digest
  updates into another.
- `mise.toml` tools and prek hook revs grouped into one PR (`dev tools`), and
  Go modules into another (`app dependencies`).
- The Go version bumped in `go.mod` and `mise.toml` together, in one PR
  (`go toolchain`).
- Go updates run `go mod tidy`, and rewrite import paths on a major bump.
- Major updates held for approval on the Dependency Dashboard. A repo opts files
  out with a later packageRule setting `dependencyDashboardApproval: false`.

Repo rules come after the preset's, so a repo rule that sets the same option
wins.

## Versioning

Callers reference a release tag (`zendern/gha-shared/setup@v2.1.0`), and their
workflow lockfile pins it to a commit. Renovate's github-actions manager bumps
the tag and relocks.

Merging to `main` releases automatically, once the merge is known checked: the
`merged` workflow runs on the push to `main`, calls [`tree-check`](#tree-check),
and re-runs `ci.yml`'s checks on the commit when `main` moved under the PR or
its caches need refreshing. Its `release` job then runs
[svu](https://github.com/caarlos0/svu) over the
[Conventional Commits](https://www.conventionalcommits.org/) since the last
tag: a `fix` is a patch, a `feat` a minor, a breaking change (`!` or
`BREAKING CHANGE`) a major. Other types release nothing, unless they change a
shipped file (`setup`, `checks`, `tree-check`, `go-private-modules`,
`pulumi-preview`, `require-ci`, `default.json`), which is at
least a patch. `mise run next-version` prints what merging the current branch would
release. Releases are immutable: a published tag can't be moved or deleted, so
a bad release is fixed by the next one.

## Development

Linting runs through [prek](https://prek.j178.dev/) using
`.pre-commit-config.yaml`, at the version pinned in `mise.toml`. The tasks run
through [mise](https://mise.jdx.dev/) (`mise.toml` holds the tasks and tool pins). Locking needs `gh` and the gh-actions-lock extension, both pinned in `mise.toml`; `mise run actions-lock` installs the extension first.

```sh
mise run setup          # once per clone: mise install, mise run deps, then prek install
mise run check          # lint everything (CI runs the same hooks through ./checks)
mise run test           # test the scripts the actions run
mise run actions-lock   # regenerate .github/workflows/actions.lock after editing a `uses:`
```

CI calls `$/setup` and `$/checks`, so each PR tests its own versions of the
actions. `gh actions-lock` rewrites the pins inside actions reached through
`$/` to tags, which is why they aren't SHAs.

### Migrating a repo from Task (required for v3)

v3 no longer installs Task, so a repo still on Taskfile.yml fails on v3 until it migrates. Pin v2 until then.

1. Add a `mise.toml` with `[tools]` pins for `gh` and `prek`, and a `[tasks.<name>]` entry for each Taskfile task, keeping the task names, except `lock`: name it `actions-lock`, so it is not mistaken for `mise lock`, which writes `mise.lock`. The `actions-lock` task depends on a `deps` task that installs the gh-actions-lock extension at a pinned version, so a repo that locks its workflows needs both.
2. Replace `task <name>` with `mise run <name>` in workflows, the pre-commit config, scripts and docs.
3. Delete `Taskfile.yml`.

Tasks with `{{.CLI_ARGS}}` become a file task under `.mise/tasks/` that forwards `"$@"`.
