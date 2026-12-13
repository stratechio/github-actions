# github-actions

Policy-free composite GitHub Actions for pull-request hygiene, called by SHA-pinned callers in the
consuming repositories. Two actions ship today:

| Action | Does | Caller job permissions |
|---|---|---|
| [`pr-attribution`](pr-attribution/action.yml) | Requires every non-exempt commit in a pull request (`base..head`) or merge-queue candidate (`origin/<base>..head`) to carry exactly one caller-specified Git trailer with an allowed value in its final non-empty paragraph | `contents: read` |
| [`pr-issue-labels`](pr-issue-labels/action.yml) | Copies the labels of the same-repository issues a pull request closes onto the pull request, additively, skipping caller-supplied label-name prefixes | `issues: read`, `pull-requests: write` |

Every policy value is a required input with no default. The actions carry no organisation-specific
rule; the caller says what, the action knows how.

## Usage

Pin by commit SHA, with the release tag in a trailing comment so Dependabot can bump both:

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
      - uses: stratechio/github-actions/pr-attribution@<40-hex commit sha> # v2.0.0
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
name: pr-issue-labels
on:
  pull_request:
    types: [opened, edited, reopened]
concurrency:
  group: pr-issue-labels-${{ github.ref }}
  cancel-in-progress: true
jobs:
  inherit:
    runs-on: ubuntu-24.04
    permissions:
      issues: read
      pull-requests: write
    steps:
      - uses: stratechio/github-actions/pr-issue-labels@<40-hex commit sha> # v1.0.0
        with:
          exclude-label-prefixes: "release:, wip-"
```

A composite action cannot add triggers or permissions: the caller lists every activity type its
policy relies on and declares the permissions above. For `pr-attribution`, `synchronize` re-checks
new commits. `edited` fires on a title or body edit, which changes nothing the action reads, and on a
base-branch change, which changes the commit range: without `edited`, a retargeted pull request keeps
its previous result until its next push or merge-queue run. The `merge_group`
trigger is needed only where a merge queue requires the check; without a queue the trigger never
fires, and `pr-attribution` needs only `contents: read` on both events. `pr-issue-labels` reads the
closing links present at the triggering event; a link added later in the sidebar takes effect on the
next `edited` run.

### Inputs

`pr-attribution`

| Input | Required | Meaning |
|---|---|---|
| `trailer-key` | yes | The trailer key, matching `^[A-Za-z][A-Za-z0-9-]*$`. |
| `allowed-values` | yes | One non-empty JSON array of the values the trailer may carry. Each value is a non-empty string without control characters and without leading or trailing whitespace. |
| `exempt-author-email-patterns` | yes | One JSON array of POSIX extended regular expressions matched against each commit's author email (`%ae`); a matching commit skips the trailer check. Pass `[]` for no exemptions. Entries are non-empty strings without control characters, and every expression is compiled up front, even on an empty commit range. |
| `remediation-hint` | no | Text printed under the failure message as written, each line indented; any ASCII control character other than a newline is printed as `?`. Empty means no hint. |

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
with rebase instead. The trailer is the commit author's own statement: the action checks that it is
present and well formed, not that it is true. An error names each failing commit by its short SHA;
commit text it echoes has every byte outside printable ASCII replaced with `?`, so a commit message
cannot inject a workflow command into the job log.

#### Exemptions

Each `exempt-author-email-patterns` entry is matched with `grep -E` against the author email the
commit records (`%ae`; `.mailmap` is not applied). Whoever creates a commit chooses that email, so an
exemption spares automated authors the rule; it does not authenticate them. Anchor each pattern
(`^...$`) so it matches the whole address. A pattern that matches the empty string, such as `x*` or
one ending in an empty alternative (`a|`), would match every address and is refused. Other
catch-all patterns, such as `.` or `@`, match every address without matching the empty string;
the action cannot tell them from a deliberate policy, so anchoring stays the caller's job.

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
3. Decide on `edited` in the `pull_request` types. v2 reads no title or body, so a title or body
   edit only repeats the same result, but `edited` also covers a base-branch change (see above).
   Without a merge queue, keep it to re-check a retargeted pull request.
4. Before the upgraded check is required, give every commit of each open pull request the trailer,
   or that pull request fails.

`pr-issue-labels`

| Input | Required | Meaning |
|---|---|---|
| `exclude-label-prefixes` | yes | Comma-separated label-name prefixes never copied; whitespace around entries is ignored. |

Both actions fail closed: an omitted, empty, or malformed policy input (a JSON input holding more
than one document included), an unresolvable commit range, an invalid regular expression, a label or
closing-issue list longer than one API page (100 entries), or any API error fails the run instead of
passing it unscanned or half-labelled; `pr-attribution` also fails on an unsupported event. `[]` is
a valid exemption list, not an empty input. The runner does not enforce a composite action's
`required:` inputs, so the shell validates them itself.

## Versioning

- Consumers pin a 40-hex commit SHA and keep the tag in the comment; Dependabot's `github-actions`
  ecosystem rewrites both when a newer tag exists.
- Releases are annotated `vX.Y.Z` tags on `main`. A tag is never moved or deleted; there is no
  floating major tag.
- Compatibility surfaces (a break is a major version): the action directory names; the input names,
  their required/default status, and their semantics; the caller permissions each action needs; the
  trigger types a caller must list; the exit semantics (0 pass, 1 fail). A new optional input with a
  behaviour-preserving default is a minor version; internal fixes, dependency bumps, and message
  wording are patches.

## Security

Anyone with write access to this repository changes what runs under every consumer's `GITHUB_TOKEN`,
including `pull-requests: write` for `pr-issue-labels`. Consumers are protected by the SHA pin plus a
reviewed bump pull request; `main` is protected, releases are tags on reviewed merges, and the
actions read untrusted event fields only through environment variables, never interpolated into the
shell. Renaming this repository, moving an action directory, or making the repository private breaks
every caller at resolution, which surfaces as a failed required check rather than a silent pass.

## Development

- `bash test/run.sh` runs the behaviour and wiring suites. Preconditions: `python3` with PyYAML
  (`python3 -m pip install pyyaml==6.0.3`), `jq`, `git`, `awk`, `grep`;
  `PYTHON=/path/to/python bash test/run.sh` selects another interpreter.
- CI runs the suites and `actionlint` on every pull request; `self-check` additionally executes the
  pull request's own `pr-attribution` bytes through a local `uses: ./pr-attribution`.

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
git fetch origin main
landed="$(gh api "repos/stratechio/github-actions/pulls/$pr" \
  --jq 'select(.merged == true and .base.ref == "main") | .merge_commit_sha')"
test -n "$landed"
git merge-base --is-ancestor "$landed" origin/main
git cat-file -e "${landed}:pr-attribution/action.yml"
git cat-file -e "${landed}:pr-issue-labels/action.yml"
git tag -a "$tag" -m "$tag" "$landed"
git push origin "refs/tags/$tag"
BASH
```

Replace `NUMBER` with the merged release PR number and `vX.Y.Z` with the release version.
For the first release, use PR #2 and `v1.0.0`. Consumers resolve the commit with
`git rev-parse vX.Y.Z^{}`. Optionally publish a GitHub release with
`gh release create vX.Y.Z --verify-tag` after the tag is pushed.

## License

Apache-2.0; see [LICENSE](LICENSE).
