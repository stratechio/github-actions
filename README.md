# github-actions

Composite GitHub Actions for pull-request checks, container builds, and project setup. Consumers
pin each action by commit SHA.

| Action | Does | Caller job permissions |
|---|---|---|
| [`pr-attribution`](pr-attribution/action.yml) | Requires every non-exempt commit in a pull request (`base..head`) or merge-queue candidate (`origin/<base>..head`) to carry exactly one configured Git trailer with an allowed value in its final non-empty paragraph | `contents: read` |
| [`pr-issue-labels`](pr-issue-labels/action.yml) | Copies the labels of the same-repository issues a pull request closes onto the pull request, additively, skipping configured label-name prefixes | `issues: read`, `pull-requests: write` |
| [`docker-build-push`](docker-build-push/action.yml) | Builds a Docker image and optionally publishes it to the GitHub Container Registry (GHCR) | `contents: read`, plus `packages: write` for publishing |
| [`setup-pnpm-node`](setup-pnpm-node/action.yml) | Sets up project-pinned pnpm and Node.js, caches the pnpm store, and optionally installs dependencies | `contents: read` for caller checkout |

The PR actions ship Stratech's non-secret policy defaults so callers can omit duplicated `with:`
blocks. All inputs are overridable. Explicitly empty or malformed policy overrides fail closed.
Pass `remediation-hint: ''` to suppress the attribution failure hint. The reusable actions, tests,
and consumer documentation must contain only public policy values and references.

## Usage

Pin by commit SHA, with the release tag in a trailing comment so Dependabot can bump both. The
pull-request examples use the default policy and omit `with:`.

```yaml
name: pr-attribution
on:
  pull_request:
    branches: [main]
    types: [opened, reopened, synchronize]
  merge_group:
    types: [checks_requested]
concurrency:
  group: pr-attribution-${{ github.ref }}
  cancel-in-progress: true
jobs:
  attribution:
    runs-on: ubuntu-24.04
    permissions:
      contents: read
    steps:
      - uses: stratechio/github-actions/pr-attribution@<40-hex commit sha> # v2.1.0
```

```yaml
name: pr-issue-labels
on:
  pull_request:
    types: [opened, edited, reopened]
concurrency:
  group: ${{ (github.event.action != 'edited' || github.event.changes.body != null || github.event.changes.base != null) && format('pr-issue-labels-{0}', github.ref) || format('pr-issue-labels-skip-{0}', github.run_id) }}
  cancel-in-progress: true
jobs:
  inherit:
    if: github.event.action != 'edited' || github.event.changes.body != null || github.event.changes.base != null
    runs-on: ubuntu-24.04
    permissions:
      issues: read
      pull-requests: write
    steps:
      - uses: stratechio/github-actions/pr-issue-labels@<40-hex commit sha> # v2.1.0
```

Any caller may override any input under `with:`; an override replaces the default rather than merging
with it:

```yaml
      - uses: stratechio/github-actions/pr-attribution@<40-hex commit sha> # v2.1.0
        with:
          trailer-key: Tool
          allowed-values: '["alpha", "beta", "none"]'
          exempt-author-email-patterns: |
            [
              "^[0-9]+\\+example\\[bot\\]@users\\.noreply\\.github\\.com$"
            ]
          remediation-hint: 'Add a "Tool: <alpha|beta|none>" trailer in the final paragraph of each commit; see CONTRIBUTING.md.'
```

```yaml
      - uses: stratechio/github-actions/pr-issue-labels@<40-hex commit sha> # v2.1.0
        with:
          exclude-label-prefixes: "release:, wip-"
```

A composite action cannot add triggers or permissions: the caller lists every activity type its
policy relies on and declares the permissions above.

For `pr-attribution`, list `opened`, `reopened`, and `synchronize`, which re-checks new commits.
`edited` is optional and the example omits it: title and body edits change nothing the action reads,
so they cost no runs. A base-branch change also fires only `edited`. Without it, a pull request
opened against another base and retargeted to `main` has no result until its next push or reopen, so
a required check keeps it blocked. If `branches` covers several bases, a pull request retargeted
between them keeps the result for its old commit range; list `edited` there. Do not filter `edited`
with a job-level `if:` on a required check, because GitHub reports a skipped job as successful.

The `merge_group` trigger is needed only where a merge queue requires the check; without a queue the
trigger never fires, and `pr-attribution` needs only `contents: read` on both events.

`pr-issue-labels` needs `edited`, because a body edit or base-branch change can change the closing
links. The job's `if:` skips title-only edits, and their separate concurrency group keeps them from
cancelling an active run. A link added later in the sidebar takes effect on the next body edit,
base-branch change, or reopen.

### Container builds

Publish from a trusted ref. If the job token lacks access to an existing GHCR package, grant the
caller repository write access in the package's Actions settings.

```yaml
name: Publish image
on:
  push:
    branches: [main]
concurrency:
  group: publish-image-${{ github.ref }}
  cancel-in-progress: false
jobs:
  publish:
    runs-on: ubuntu-24.04
    permissions:
      contents: read
      packages: write
    steps:
      - uses: stratechio/github-actions/docker-build-push@<40-hex commit sha> # <release tag>
        id: image
        with:
          push: 'true'
```

The concurrency group keeps publishes for a ref from overlapping, so a slow run cannot overwrite the
`latest` of a newer run that started after it. GitHub keeps one waiting run per group and cancels it
when another arrives, so that commit gets no image; re-running an older run still moves `latest` back.

Use a `pull_request` workflow for build-only verification. Registry login and metadata generation
run only when publishing.

```yaml
name: Verify image build
on: pull_request
jobs:
  build:
    runs-on: ubuntu-24.04
    permissions:
      contents: read
    steps:
      - uses: stratechio/github-actions/docker-build-push@<40-hex commit sha> # <release tag>
        with:
          push: 'false'
```

### Set up pnpm and Node.js

Check out the caller repository first. Use a runner that supports JavaScript actions on Node 24.
The composite selects pnpm from `package.json` and passes the validated `.node-version` file to
`actions/setup-node`. Both files and `pnpm-lock.yaml` must be readable in the selected directory.

For a root project, add this step after checkout.

```yaml
- uses: stratechio/github-actions/setup-pnpm-node@<40-hex commit sha> # vX.Y.Z
```

For a subdirectory project with a pre-install guard, keep the guard and installation in the caller.

```yaml
- uses: stratechio/github-actions/setup-pnpm-node@<40-hex commit sha> # vX.Y.Z
  with:
    working-directory: frontend
    install: 'false'
- run: node scripts/check-node.mjs
  working-directory: frontend
- run: pnpm install --frozen-lockfile
  working-directory: frontend
```

Both modes use `actions/setup-node` to cache the pnpm store keyed by the selected lockfile.
Store discovery runs from the checkout root and assumes the project uses that same store.
The cache does not include `node_modules`.

With `install: 'false'`, run the install later in the same job. Without it, when no cache entry
exists yet, the cache save either fails the job or saves a store without the project's dependencies,
which later jobs reuse until the lockfile changes. Jobs that need only Node.js should use
`actions/setup-node` directly.

### Inputs

`pr-attribution`

| Input | Required | Default | Meaning |
|---|---|---|---|
| `trailer-key` | no | `Agent` | The trailer key, matching `^[A-Za-z][A-Za-z0-9-]*$`. |
| `allowed-values` | no | `["claude", "codex", "gemini", "opencode", "copilot", "none"]` | One non-empty JSON array of the values the trailer may carry. Each value is a non-empty string without control characters and without leading or trailing whitespace. |
| `exempt-author-email-patterns` | no | `["^[0-9]+\\+(dependabot\|github-actions)\\[bot\\]@users\\.noreply\\.github\\.com$"]` | One JSON array of POSIX extended regular expressions matched against each commit's author email (`%ae`); a matching commit skips the trailer check. Pass `[]` for no exemptions. Entries are non-empty strings without control characters. Every expression is compiled up front, even on an empty commit range, and any grep diagnostic fails validation. |
| `remediation-hint` | no | `Add exactly one trailer using the configured key and an allowed value in the final paragraph of each commit.` | Text printed under the failure message as written, each line indented. Any ASCII control character other than a newline is printed as `?`. Pass `''` to suppress the hint. |

#### The trailer rule

Each commit in the range whose author email matches no exemption pattern must pass these steps:

1. The message splits into paragraphs at blank lines. A line holding only ASCII whitespace (space,
   tab, carriage return, vertical tab, form feed) counts as blank, and a trailing carriage return is
   dropped from every line, so CRLF messages pass.
2. The first paragraph is the subject. A message without a paragraph after it fails, and so does a
   trailer written on the line directly after the subject.
3. In the final paragraph, a trailer line is a line that starts with `<trailer-key>:`, compared
   case-insensitively. There must be exactly one: none fails, and two or more fail. A line that
   only resembles one (a longer key such as `<trailer-key>-Id:`, an indented line, or a space before
   the colon) is ignored, and so is any line in an earlier paragraph.
4. That line must equal `<trailer-key>: <value>` byte for byte for one of `allowed-values`: the
   key's exact case, one space, and nothing after the value on that line.

The rule reads lines, not Git's trailer syntax. Other lines may share the final paragraph, such as
`Closes #N` or `Signed-off-by: ...`, and an indented line after the trailer is ignored, where Git
would read it as a continuation of the trailer's value. A merge commit in the range is checked like
any other commit. GitHub's "Update branch" merge writes one without a trailer, so update the branch
with rebase instead. The trailer records the commit author's own statement. The action checks for
its presence and validates the format. For an invalid trailer, the error reports only the commit's
short SHA and the expected trailer format.

#### Exemptions

Each `exempt-author-email-patterns` entry is matched with `grep -E` against the author email the
commit records (`%ae`; `.mailmap` is not applied). Whoever creates a commit chooses that email, so an
exemption spares automated authors the rule; it does not authenticate them. Anchor each pattern
(`^...$`) so it matches the whole address. The action refuses patterns that match the empty string
because patterns such as `x*` can exempt every address. Review patterns that only match non-empty
addresses as well. For example, an unanchored `@` can still exempt every email address.

#### Events

`pull_request` checks the pull request's own commits, `base.sha..head.sha`. `merge_group` checks a
merge-queue candidate, as below. Every other event fails the run, `pull_request_target` included.

#### Merge-queue candidates

On a `merge_group` event the action validates the candidate without calling the GitHub API:

- The candidate's ref must match
  `refs/heads/gh-readonly-queue/<base branch>/pr-<number>-<sha>`, whose `<base branch>` must equal
  the event's base ref, and the candidate head SHA must be a 40-hex commit SHA.
- The commit range is `origin/<base branch>..<candidate head>`: every commit the candidate would add
  to the base branch, including those of any entry queued ahead of it, and none already landed.
- Use the rebase merge method. With the merge or squash method GitHub writes the candidate's own
  commit message, which fails the rule unless it ends with a valid trailer.
- An unparsable ref, a base mismatch, an invalid SHA, or an unresolvable range fails the run.

#### Upgrading from v1

v1 failed a pull request whose title, body, or commit messages matched caller-supplied patterns.
v2 checks commit messages only, for the trailer above. To move a caller from v1 to v2:

1. Replace `patterns` with `trailer-key`, `allowed-values`, and `exempt-author-email-patterns`
   (`[]` for none). Nothing in v2 replaces the pattern scan.
2. Drop `pull-requests: read` from the job's permissions; v2 makes no API call.
3. Remove `edited` from the `pull_request` types unless `branches` covers several bases. v2 reads no
   title or body, so those edits only repeat the same result. See the retargeting tradeoff under
   [Usage](#usage).
4. Add the trailer to every non-exempt commit in an open pull request before making the upgraded
   check required.

`pr-issue-labels`

| Input | Required | Default | Meaning |
|---|---|---|---|
| `exclude-label-prefixes` | no | `stage:` | Comma-separated label-name prefixes never copied; whitespace around entries is ignored. |

The PR actions fail closed: when a caller omits an input, GitHub Actions supplies the documented
default above; when a caller passes an explicitly empty or malformed policy input (a JSON input
holding more than one document included), or when the shell is invoked directly with an unset policy
variable, the shell validates it and fails the run instead of passing it unscanned or half-labelled.
An unresolvable commit range, an invalid regular expression, a label or closing-issue list longer
than one API page (100 entries), or any API error also fails the run; `pr-attribution` also fails on
an unsupported event. `[]` is a valid exemption list, not an empty input. Pass `remediation-hint: ''`
to disable the failure hint.

`docker-build-push`

| Input | Required | Default | Meaning |
|---|---|---|---|
| `push` | yes |  | Set exactly `'true'` to publish or `'false'` to verify the build. |
| `checkout` | no | `'true'` | Check out the triggering revision without persisting Git credentials. Set `'false'` to use the caller's existing working tree, including files generated by earlier steps. |
| `context` | no | `.` | Build context directory relative to the workspace. |
| `file` | no | `Dockerfile` | Dockerfile path relative to the workspace. |
| `image` | no | `ghcr.io/${{ github.repository }}` | One GHCR image name without a tag or digest. The metadata action lowercases the name. |
| `token` | no | `${{ github.token }}` | Credential for GHCR login in publish mode. |
| `cache-mode` | no | `max` | GitHub Actions cache export mode, `max` or `min`. Both build modes import and export the BuildKit cache. |

Use paths that resolve inside the workspace and have no trailing whitespace. Set `context: ./site`
and `file: ./site/Dockerfile` for a subdirectory build. For publishing, the Git working tree that
contains the build context must have `HEAD` matching `GITHUB_SHA`. The action applies OCI labels
and the `sha-<short>` tag, with `latest` added on the default branch. The `tags` and `digest` outputs
are the newline-separated image tags and published digest. In the example, use
`steps.image.outputs.tags` and `steps.image.outputs.digest`. Both outputs are empty in build-only runs.

`setup-pnpm-node`

| Input | Required | Default | Meaning |
|---|---|---|---|
| `working-directory` | no | `.` | Literal directory relative to the checkout workspace. Use forward slashes and keep the path inside the workspace. The job's `defaults.run.working-directory` has no effect on this input. |
| `install` | no | `'true'` | Runs `pnpm install --frozen-lockfile` in the selected directory. Use `'false'` to set up the tools and store cache before running caller-owned guards and installation. Other values fail validation. |

## Versioning

- Consumers pin a 40-hex commit SHA and keep the tag in the comment; Dependabot's `github-actions`
  ecosystem rewrites both when a newer tag exists.
- Releases are annotated `vX.Y.Z` tags on `main`. A tag is never moved or deleted; there is no
  floating major tag.
- Compatibility surfaces (a break is a major version): the action directory names; removing or
  renaming inputs, making optional inputs required, or changing input validation semantics; the
  caller permissions each action needs; the trigger types a caller must list; the exit semantics
  (0 pass, 1 fail). Adding an optional input or adding/updating Stratech's non-secret defaults while
  keeping existing explicit `with:` callers compatible is a minor version (note: external callers
  omitting inputs receive Stratech's defaults rather than failing closed); internal fixes,
  dependency bumps, and message wording are patches.

## Security

Anyone with write access to this repository changes what runs under every consumer's `GITHUB_TOKEN`,
including `pull-requests: write` for `pr-issue-labels` and `packages: write` for image publishing.
Consumers are protected by the SHA pin plus a reviewed bump pull request.
`main` is protected, releases are tags on reviewed merges, and the
actions read untrusted event fields only through environment variables, never interpolated into the
shell. Renaming this repository, moving an action directory, or making the repository private breaks
every caller at resolution, which surfaces as a failed required check rather than a silent pass.

## Development

- `bash test/run.sh` runs the behaviour and wiring suites. Preconditions: `python3` with PyYAML
  (`python3 -m pip install pyyaml==6.0.3`), `jq`, `git`, `awk`, `grep`;
  `PYTHON=/path/to/python bash test/run.sh` selects another interpreter.
- CI runs the suites and `actionlint` on every pull request; `self-check` additionally executes the
  pull request's own `pr-attribution` bytes through a local `uses: ./pr-attribution`.
- The [Docker smoke workflow](.github/workflows/docker-build-push-smoke.yml) runs a build-only
  check with the pull request's `docker-build-push` action and a fixture Dockerfile. On every push
  to `main` it also publishes a smoke image to GHCR and compares its tags, digest, and revision
  label with the action's outputs and the commit.
- The [pnpm/Node self-check workflow](.github/workflows/setup-pnpm-node-self-check.yml) exercises
  the pull request's `setup-pnpm-node` action across root and nested fixture projects with
  automatic and caller-owned installs.

### Release

After a pull request has merged, tag the commit GitHub added to `main`. This repository uses
rebase merge, which rewrites the pull request commits and creates no merge commit. For a merged,
rebased pull request, GitHub's `merge_commit_sha` is the commit the base branch was updated to;
before merge it is only a test merge commit. Fetch `main` and verify the landed commit and action
files before creating an immutable tag:

```bash
bash -euo pipefail <<'BASH'
pr=NUMBER
tag=vX.Y.Z
[[ "$pr" =~ ^[0-9]+$ ]]
[[ "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]
git fetch --tags origin main
landed="$(gh api "repos/stratechio/github-actions/pulls/$pr" \
  --jq 'select(.merged == true and .base.ref == "main") | .merge_commit_sha')"
test -n "$landed"
git merge-base --is-ancestor "$landed" origin/main
git cat-file -e "${landed}:pr-attribution/action.yml"
git cat-file -e "${landed}:pr-issue-labels/action.yml"
git cat-file -e "${landed}:docker-build-push/action.yml"
git cat-file -e "${landed}:setup-pnpm-node/action.yml"
previous="$(git describe --tags --abbrev=0 --match 'v[0-9]*' "$landed")"
if ! git diff --quiet "$previous" "$landed" -- docker-build-push; then
  smoke="$(gh api "repos/stratechio/github-actions/commits/$landed/check-runs?check_name=docker-build-push-publish-smoke&filter=latest" \
    --jq '[.check_runs[] | select(.app.slug == "github-actions") | .conclusion] | first // "missing"')"
  if [[ "$smoke" != success ]]; then
    echo "docker-build-push changed since $previous, but its publish smoke result on $landed is: $smoke" >&2
    exit 1
  fi
fi
git tag -a "$tag" -m "$tag" "$landed"
git push origin "refs/tags/$tag"
BASH
```

Replace `NUMBER` with the merged release PR number and `vX.Y.Z` with the release version.

If `docker-build-push` changed since the previous tag, the script stops unless the
`docker-build-push-publish-smoke` job succeeded on the landed commit. `missing` means the job has not
finished or never ran on that commit. Wait for a running job, or re-run a failed one, and start the
script again. A commit that landed before the job existed cannot pass; release a later one.

Consumers resolve the commit with `git rev-parse vX.Y.Z^{}`. Optionally publish a GitHub release with
`gh release create vX.Y.Z --verify-tag` after the tag is pushed.

## License

Apache-2.0; see [LICENSE](LICENSE).
