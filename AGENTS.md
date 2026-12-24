# github-actions

Public repository of composite GitHub Actions carrying
Stratech's non-secret policy defaults, called by SHA-pinned callers in several independently owned
repositories. Apache-2.0. The [README](README.md) is the consumer-facing contract; this file is the
standing brief for agents changing the repository.

## Invariants

- **Non-secret defaults only; zero secrets, private repos, or internal paths.** `*/action.yml`,
  `test/`, and `README.md` may carry Stratech's non-secret policy defaults (trailer key, allowed
  agent IDs, standard GitHub bot author-email exemptions, generic remediation hint, and `stage:`
  label-prefix exclusion), but never secrets, private repository names, or internal file paths.
  Every defaulted input stays overridable. An explicit empty or malformed policy override (and an
  unset policy env var on direct shell execution) still fails closed in the shell. Pass
  `remediation-hint: ''` to suppress the hint. This repository's own workflow callers under
  `.github/workflows/` are consumer configuration, not part of the reusable surface.
- **Untrusted data never reaches the shell by interpolation.** Event fields and inputs pass through
  `env:`; no `run:` block contains `${{`. Third-party actions are pinned to a 40-hex commit SHA with
  the version in a trailing comment.
- **Fail closed.** An unresolvable commit range, an empty, unset, or malformed policy override, an
  invalid regular expression, an unsupported event (`pr-attribution`), an API list cut at its page
  size (`pageInfo.hasNextPage`), or any API error fails the run. A change that turns one of these
  into a pass is a defect.
- **Tests move with the shell.** An action change updates its behaviour suite in the same pull
  request; the wiring suite pins the step shape, defaults, `env` maps, and pins. `bash test/run.sh`
  must pass before a pull request is opened.
- **Compatibility surfaces** (a break is a major version): action directory names; removing or
  renaming inputs, making optional inputs required, or breaking explicit `with:` callers; the caller
  permissions each action needs; the trigger types a caller must list; exit semantics. Adding or
  updating Stratech's non-secret defaults while preserving explicit `with:` callers is a minor
  version. See the README's Versioning section.
- **Merge-queue candidates are first-class events.** `pr-attribution` scans a `merge_group`
  candidate's commits from `origin/<base>` to its head without calling the GitHub API; the
  workspace merge-queue rollout
  ([ADR-0099](https://github.com/stratechio/stratech-ops/blob/main/decisions/0099-native-merge-queue.md))
  relies on it. Never derive a candidate's range from `HEAD^1` or from the event's `base_sha`: on a
  rebase-method candidate they point at unlanded commits.

## Layout

| Path | Holds |
|---|---|
| `pr-attribution/action.yml`, `pr-issue-labels/action.yml` | Pull-request checks and label inheritance |
| `docker-build-push/action.yml` | Docker build verification and GHCR publishing |
| `setup-pnpm-node/action.yml` | Pinned pnpm and Node.js setup, store caching, and optional install |
| `test/*.test.sh`, `test/run.sh` | Bash wrappers around Python `unittest` suites (PyYAML `BaseLoader`, stub `gh`, real `jq` and `git`) |
| `.github/workflows/ci.yml` | Required checks `test` and `actionlint` |
| `.github/workflows/self-check.yml` | Runs the pull request's own `pr-attribution` bytes through a local `uses:` |
| `.github/workflows/docker-build-push-smoke.yml` | Required check `docker-build-push-smoke` (build-only); on pushes to `main`, `docker-build-push-publish-smoke` publishes and verifies a smoke image, which the release script requires when the Docker action changed |
| `.github/workflows/setup-pnpm-node-self-check.yml` | Exercises root and nested pnpm setup, install, and setup-only on hosted runners |
| `.github/workflows/pr-attribution.yml`, `pr-issue-labels.yml` | This repository's own consumer-form callers, pinned like every other consumer's |
| `.github/dependabot.yml` | Weekly `github-actions` updates for the workflows and each action directory |

## Working here

- Run the suites with `bash test/run.sh`. Preconditions: `python3` with PyYAML 6.0.3, `jq`, `git`,
  `awk`, `grep`; `PYTHON=` selects the interpreter. `actionlint` is optional locally and mandatory in CI.
- Release procedure: follow [README.md#release](README.md#release). Fetch `main`, verify the merged
  pull request's landing commit, and tag that exact commit as an annotated `vX.Y.Z`. GitHub rebase
  merges create no merge commit. Never move or delete a tag. Consumers pin the commit the tag points
  at, bumped by Dependabot.
- Report follow-ups as issues in this repository, labelled with the shared `kind:`, `stage:`, and
  `sev:` families.

## Session branches, push for review (remote-first main)

This repository is remote-first per the workspace decision record
[ADR-0098](https://github.com/stratechio/stratech-ops/blob/main/decisions/0098-github-actions-composite-callers.md):
create session branches from `origin/main` in a dedicated worktree, publish them for pull-request
review, and never merge locally. `main` is protected with required checks, required conversation
resolution, linear history, and administrator enforcement; the merge method is rebase only. Commits
follow Conventional Commits and carry a standardized `Agent: <id>` trailer in their final paragraph.

## Workspace standards

The owning workspace is [stratechio/stratech-ops](https://github.com/stratechio/stratech-ops). Its
lint (`stratech-lint`, run from this repository's root before finishing) checks this file, the
`CLAUDE.md` importer, Markdown format, self-containment, branch protection, and the merge method.
