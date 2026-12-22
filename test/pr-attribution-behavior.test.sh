#!/usr/bin/env bash
# Exercise the actual `run:` block of pr-attribution/action.yml on both its
# shipped default inputs and synthetic caller-override inputs against commits
# in real temporary git repositories, covering pull_request, merge_group,
# bot-author exemptions, CRLF/paragraph edge cases, and every fail-closed
# policy/revision path.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
PYTHON="${PYTHON:-python3}"

# Preconditions, inline: the suite depends on nothing outside this repository.
missing=0
if ! command -v "$PYTHON" >/dev/null 2>&1; then
  echo "MISSING: $PYTHON — install with: brew install python@3.14" >&2
  missing=1
elif ! "$PYTHON" -c 'import yaml' >/dev/null 2>&1; then
  echo "MISSING: pyyaml — install with: $PYTHON -m pip install pyyaml==6.0.3" >&2
  missing=1
fi
command -v jq >/dev/null 2>&1 \
  || { echo "MISSING: jq — install with: brew install jq" >&2; missing=1; }
command -v git >/dev/null 2>&1 \
  || { echo "MISSING: git — install with: brew install git" >&2; missing=1; }
command -v awk >/dev/null 2>&1 \
  || { echo "MISSING: awk is required" >&2; missing=1; }
[ "$missing" -eq 0 ] || exit 2

"$PYTHON" - "$ROOT" <<'PY'
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import textwrap
import unittest
from unittest.mock import patch

import yaml

root = Path(sys.argv.pop())
reference = root / 'pr-attribution/action.yml'
# BaseLoader keeps every scalar a string (no YAML 1.1 booleans or integers),
# which is how the runner hands `with:` and `env:` values to a step.
action = yaml.load(reference.read_text(), Loader=yaml.BaseLoader)

# Shipped non-secret defaults read straight from pr-attribution/action.yml,
# simulating an omitted `with:` block at the GitHub Actions runner boundary.
DEFAULT_KEY = action['inputs']['trailer-key']['default']
DEFAULT_ALLOWED = action['inputs']['allowed-values']['default']
DEFAULT_EXEMPT = action['inputs']['exempt-author-email-patterns']['default']
DEFAULT_HINT = action['inputs']['remediation-hint']['default']

# Synthetic override fixtures prove callers can replace every defaulted input.
KEY = 'Tool'
ALLOWED = json.dumps(['alpha', 'beta', 'none'])
EXEMPT = json.dumps([r'^[0-9]+\+example\[bot\]@users\.noreply\.github\.com$'])
SELF_TEST_LINE = 'pr-attribution: self-test OK (an unresolvable range fails closed)'
FAIL_LINE = f"FAIL: one or more commits do not carry a valid '{KEY}:' trailer."
BOT_EMAIL = '12345+example[bot]@users.noreply.github.com'
DEPENDABOT_EMAIL = '49699333+dependabot[bot]@users.noreply.github.com'
GHA_BOT_EMAIL = '41898282+github-actions[bot]@users.noreply.github.com'
OTHER_BOT_EMAIL = '99999+other[bot]@users.noreply.github.com'
# Each policy input's own refusal, as the shell prints it on stderr.
KEY_REFUSAL = "FAIL: pr-attribution: 'trailer-key' must match"
ALLOWED_REFUSAL = "FAIL: pr-attribution: 'allowed-values' must be one non-empty JSON array"
EXEMPT_REFUSAL = "FAIL: pr-attribution: 'exempt-author-email-patterns' must be one JSON array"


class AttributionBehaviorTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.temp = tempfile.TemporaryDirectory(prefix='pr-attribution-behavior-')
        cls.addClassCleanup(cls.temp.cleanup)
        cls.root = Path(cls.temp.name)
        cls.steps = action['runs']['steps']
        cls.scan = [step for step in cls.steps if 'run' in step]
        if len(cls.scan) != 1:
            raise AssertionError('expected exactly one shipped shell block')
        cls.shell = cls.scan[0]['run']
        cls.git('init', '-q', '-b', 'main')
        cls.base = cls.commit('test: landed base without trailer')
        cls.clean_head = cls.commit('feat: valid commit\n\nTool: alpha\n')
        cls.dirty = cls.commit('test: missing trailer')
        cls.after_dirty = cls.commit('test: valid after dirty\n\nTool: none\n')

    @classmethod
    def git(cls, *args, email='dev@example.invalid'):
        return subprocess.check_output([
            'git', '-c', 'core.hooksPath=/dev/null', '-c', 'commit.gpgsign=false',
            '-c', 'user.name=Test', '-c', f'user.email={email}',
            '-C', str(cls.root), *args], text=True, stderr=subprocess.STDOUT).strip()

    @classmethod
    def commit(cls, message, email='dev@example.invalid'):
        # Pass the raw message via a file with --cleanup=verbatim so CRLF and
        # whitespace-only separator lines reach git objects unchanged.
        msg_file = cls.root / '.git' / 'test-commit-msg'
        msg_file.write_bytes(message.encode('utf-8'))
        cls.git('commit', '--allow-empty', '--cleanup=verbatim', '-q', '-F', str(msg_file),
                email=email)
        return cls.git('rev-parse', 'HEAD')

    def commit_range(self, *specs):
        base = self.git('rev-parse', 'HEAD')
        head = base
        for spec in specs:
            if isinstance(spec, tuple):
                msg, email = spec
                head = self.commit(msg, email=email)
            else:
                head = self.commit(spec)
        return base, head

    def invoke(self, base=None, head=None, event='pull_request', key=KEY, allowed=ALLOWED,
               exempt=EXEMPT, hint='', raw=False):
        # None leaves the corresponding variable unset for direct-shell fail-closed checks.
        # raw=True returns bytes: text mode would fold a bare '\r' into '\n'.
        env = dict(os.environ, EVENT_NAME=event,
                   BASE_SHA=self.base if base is None else base,
                   HEAD_SHA=self.clean_head if head is None else head,
                   MG_HEAD_SHA='', MG_HEAD_REF='', MG_BASE_REF='',
                   REMEDIATION_HINT=hint)
        for env_name, val in (('TRAILER_KEY', key),
                              ('ALLOWED_VALUES', allowed),
                              ('EXEMPT_AUTHOR_EMAIL_PATTERNS', exempt)):
            if val is None:
                env.pop(env_name, None)
            else:
                env[env_name] = val
        args = ['bash', '--noprofile', '--norc', '-e', '-o', 'pipefail', '-c', self.shell]
        if raw:
            return subprocess.run(args, cwd=self.root, env=env, input=b'', capture_output=True)
        return subprocess.run(args, cwd=self.root, env=env, input='', text=True,
                              capture_output=True)

    def assert_pass(self, checked, exempted=0, **inputs):
        result = self.invoke(**inputs)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn(SELF_TEST_LINE, result.stdout)
        self.assertIn(f'pr-attribution: OK ({checked} commit(s) checked, {exempted} exempted)',
                      result.stdout)
        self.assertNotIn('ERROR:', result.stdout)
        return result

    def assert_fail(self, snippet, **inputs):
        result = self.invoke(**inputs)
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn(SELF_TEST_LINE, result.stdout)
        self.assertIn(snippet, result.stdout)
        self.assertIn(FAIL_LINE, result.stdout)
        self.assertNotIn('pr-attribution: OK', result.stdout)
        return result

    def test_valid_commit_shapes_pass(self):
        cases = [
            'feat: simple two-paragraph commit\n\nTool: alpha\n',
            'fix: shares footer with Closes and Refs\n\nExplain why.\n\nCloses #12\nRefs: #10\nTool: beta\n',
            'chore: trailer before Closes in same paragraph\n\nBody.\n\nTool: none\nCloses #99\n',
            'feat: CRLF endings from web UI\r\n\r\nBody line.\r\n\r\nTool: none\r\n\r\n',
            'feat: whitespace-only blank separator\n   \t  \nTool: alpha\n  \n',
            'Revert "feat: old"\n\nThis reverts commit 1234567.\n\nSigned-off-by: Jane <j@example.invalid>\nTool: beta\n',
            "feat: literal shell chars $(exit 77) `exit 77` $HOME\n\nTool: alpha\n",
        ]
        for msg in cases:
            with self.subTest(msg=msg):
                base, head = self.commit_range(msg)
                self.assert_pass(1, base=base, head=head)

    def test_multiple_valid_commits_in_one_pr_pass(self):
        base, head = self.commit_range(
            'feat: first\n\nTool: alpha\n',
            'test: second\n\nTool: beta\n',
            'docs: manual tweak\n\nTool: none\n',
        )
        self.assert_pass(3, base=base, head=head)

    def test_subject_only_and_missing_trailer_fail(self):
        base, head = self.commit_range('feat: subject only without footer\n')
        self.assert_fail('has no trailer paragraph', base=base, head=head)

        base, head = self.commit_range('feat: body without trailer\n\nJust prose here.\n')
        self.assert_fail("is missing required 'Tool: <value>' trailer", base=base, head=head)

    def test_prose_in_earlier_paragraph_cannot_spoof_missing_footer(self):
        base, head = self.commit_range(
            'docs: mention trailer in body\n\nTool: alpha\n\nClosing paragraph without trailer.\n'
        )
        self.assert_fail("is missing required 'Tool: <value>' trailer", base=base, head=head)

        base, head = self.commit_range(
            'docs: trailer separated by blank line from Closes\n\nTool: alpha\n\nCloses #5\n'
        )
        self.assert_fail("is missing required 'Tool: <value>' trailer", base=base, head=head)

    def test_one_bad_commit_among_valid_commits_fails(self):
        base, head = self.commit_range(
            'feat: good first\n\nTool: alpha\n',
            'fix: forgot trailer\n\nBody.\n',
            'test: good third\n\nTool: beta\n',
        )
        self.assert_fail("is missing required 'Tool: <value>' trailer", base=base, head=head)

    def test_duplicate_trailers_fail(self):
        for msg in [
            'feat: two valid\n\nTool: alpha\nTool: beta\n',
            'feat: mixed case duplicate\n\nTool: alpha\ntool: alpha\n',
            'feat: valid plus invalid\n\nTool: alpha\nTool: bogus\n',
        ]:
            with self.subTest(msg=msg):
                base, head = self.commit_range(msg)
                self.assert_fail("has 2 'Tool:' trailers", base=base, head=head)

    def test_wrong_case_spacing_or_disallowed_values_fail(self):
        for bad in [
            'tool: alpha',
            'TOOL: alpha',
            'Tool: Alpha',
            'Tool: unknown',
            'Tool:  alpha',
            'Tool: alpha ',
            'Tool:alpha',
            'Tool:',
            'Tool: ',
        ]:
            with self.subTest(bad=bad):
                base, head = self.commit_range(f'feat: bad trailer\n\n{bad}\n')
                self.assert_fail(
                    f"commit {head[:12]} has invalid trailer; expected exact 'Tool: <allowed-value>'",
                    base=base, head=head)

    def test_exempt_author_email_patterns(self):
        base, head = self.commit_range(
            ('build(deps): automated bump\n', BOT_EMAIL),
            'feat: normal commit\n\nTool: alpha\n',
        )
        self.assert_pass(1, exempted=1, base=base, head=head)

        # Unlisted bot email is NOT exempted.
        base, head = self.commit_range(('feat: unlisted bot commit\n', OTHER_BOT_EMAIL))
        self.assert_fail('has no trailer paragraph', base=base, head=head)

        # An explicit [] exempts nobody, BOT_EMAIL included. An empty or
        # omitted input is a policy error (test_invalid_policy_inputs_fail_closed).
        base, head = self.commit_range(('build(deps): bump\n', BOT_EMAIL))
        self.assert_fail('has no trailer paragraph', base=base, head=head, exempt='[]')

        # A pattern starting with '-' is not parsed as a grep option, neither
        # by the up-front validation nor by the match. (An anchored '^-...'
        # would not start with '-' and would prove nothing.)
        base, head = self.commit_range(('chore: dash email\n', '-bot@example.invalid'))
        self.assert_pass(0, exempted=1, base=base, head=head,
                         exempt=json.dumps(['-bot@example\\.invalid$']))

    def test_empty_and_isolated_commit_ranges_pass(self):
        # Empty range (BASE == HEAD) passes; landed dirty commits before BASE are ignored.
        self.assert_pass(0, exempted=0, base=self.base, head=self.base)
        self.assert_pass(1, exempted=0, base=self.dirty, head=self.after_dirty)

    def test_invalid_revisions_and_unsupported_events_fail_closed(self):
        missing = '0123456789abcdef0123456789abcdef01234567'
        for base, head, which in [(missing, self.clean_head, 'base'),
                                  (self.base, missing, 'head'),
                                  ('', self.clean_head, 'base'),
                                  (self.base, '', 'head')]:
            with self.subTest(base=base, head=head):
                result = self.invoke(base=base, head=head)
                self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
                self.assertIn(f'cannot resolve {which} revision', result.stderr)
                self.assertIn("cannot scan this pull request's commit range", result.stderr)
                self.assertEqual(result.stdout, SELF_TEST_LINE + '\n')

        for event in ('', 'push', 'issue_comment', 'pull_request_target',
                      'pull_request_review', 'PULL_REQUEST', 'pull_request '):
            with self.subTest(event=event):
                result = self.invoke(event=event)
                self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
                self.assertIn(f"unsupported event '{event}'", result.stderr)
                self.assertNotIn('pr-attribution: OK', result.stdout)

    def test_block_scalar_json_inputs_are_accepted(self):
        allowed_block = textwrap.indent(json.dumps(['alpha', 'beta'], indent=2), '  ') + '\n'
        exempt_block = textwrap.indent(json.dumps([r'^bot@example\.invalid$'], indent=2), '  ') + '\n'
        base, head = self.commit_range(
            ('chore: bot\n', 'bot@example.invalid'),
            'feat: alpha\n\nTool: alpha\n',
        )
        self.assert_pass(1, exempted=1, base=base, head=head,
                         allowed=allowed_block, exempt=exempt_block)

    def test_remediation_hint_is_printed_only_on_failure(self):
        hint = 'Add the required trailer.\nSee the contributing guide.'
        base, head = self.commit_range('fix: no trailer\n')
        result = self.assert_fail('has no trailer paragraph', base=base, head=head, hint=hint)
        self.assertIn(FAIL_LINE + '\n      Add the required trailer.\n      See the contributing guide.\n',
                      result.stdout)

        result = self.assert_fail('has no trailer paragraph', base=base, head=head)
        self.assertTrue(result.stdout.endswith(FAIL_LINE + '\n'), result.stdout)

        result = self.assert_pass(1, hint=hint)
        self.assertNotIn('Add the required trailer.', result.stdout + result.stderr)

    def merge_range(self, merge_message):
        # base -> side commit, base -> main commit, then a --no-ff merge of the
        # two: base..merge holds both parents and the merge commit itself.
        base = self.git('rev-parse', 'HEAD')
        side = self.commit('feat: side change\n\nTool: alpha\n')
        self.git('checkout', '-q', '--detach', base)
        self.commit('feat: main change\n\nTool: beta\n')
        msg_file = self.root / '.git' / 'test-merge-msg'
        msg_file.write_bytes(merge_message.encode('utf-8'))
        self.git('merge', '--no-ff', '-q', '--cleanup=verbatim', '-F', str(msg_file), side)
        return base, self.git('rev-parse', 'HEAD')

    def test_merge_commits_need_the_trailer(self):
        # A merge commit is a commit of the range like any other. GitHub's
        # "Update branch" merge writes one without a trailer.
        base, head = self.merge_range("Merge branch 'main' into feature\n")
        self.assert_fail('has no trailer paragraph', base=base, head=head)

        base, head = self.merge_range("Merge branch 'main' into feature\n\nTool: none\n")
        self.assert_pass(3, base=base, head=head)

    def test_mailmap_cannot_grant_or_remove_an_exemption(self):
        # The exemption reads %ae, which .mailmap never rewrites (%aE would).
        # A pull request can add a .mailmap; it must not change who is exempt.
        mailmap = self.root / '.mailmap'
        self.addCleanup(mailmap.unlink, missing_ok=True)
        mailmap.write_text(f'Bot <{BOT_EMAIL}> <dev@example.invalid>\n'
                           f'Dev <dev@example.invalid> <{BOT_EMAIL}>\n')
        base, head = self.commit_range('feat: human commit mapped to the bot\n')
        self.assert_fail('has no trailer paragraph', base=base, head=head)

        base, head = self.commit_range(('build(deps): bot commit mapped to a human\n', BOT_EMAIL))
        self.assert_pass(0, exempted=1, base=base, head=head)

    def test_key_lookalikes_neither_satisfy_nor_count(self):
        # Only a line that starts with "<key>:" in any case is a trailer line.
        # A longer key, an indented line, or a space before the colon is not.
        for lookalike in ('Tool-Session: alpha', '  Tool: alpha', '\tTool: alpha',
                          'Tool : alpha', 'Toolbox: alpha'):
            with self.subTest(lookalike=lookalike):
                base, head = self.commit_range(f'feat: lookalike\n\n{lookalike}\n')
                self.assert_fail("is missing required 'Tool: <value>' trailer",
                                 base=base, head=head)

                base, head = self.commit_range(
                    f'feat: lookalike beside a valid trailer\n\n{lookalike}\nTool: alpha\n')
                self.assert_pass(1, base=base, head=head)

    def test_footer_edge_cases(self):
        # Prose in an earlier paragraph neither satisfies nor fails the check.
        base, head = self.commit_range(
            'docs: quote trailers in the body\n\nTool: bogus\nTool: beta\n\nTool: alpha\n')
        self.assert_pass(1, base=base, head=head)

        # No trailing newline, with LF or CRLF line endings.
        for msg in ('feat: no final newline\n\nTool: alpha',
                    'feat: no final newline\r\n\r\nTool: alpha'):
            with self.subTest(msg=msg):
                base, head = self.commit_range(msg)
                self.assert_pass(1, base=base, head=head)

        # A trailer on the line after the subject is part of the subject
        # paragraph, so the commit has no trailer paragraph at all.
        base, head = self.commit_range('feat: trailer glued to the subject\nTool: alpha\n')
        self.assert_fail('has no trailer paragraph', base=base, head=head)

    def assert_policy_refused(self, message, **inputs):
        # A policy refusal happens before any commit is read: nothing on
        # stdout, the input's own message on stderr.
        result = self.invoke(**inputs)
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn(message, result.stderr)
        self.assertEqual(result.stdout, '')
        return result

    def test_shipped_defaults_enforce_agent_trailer_and_bot_exemptions(self):
        defaults = dict(key=DEFAULT_KEY, allowed=DEFAULT_ALLOWED,
                        exempt=DEFAULT_EXEMPT, hint=DEFAULT_HINT)
        base, head = self.commit_range(
            ('build(deps): dependabot bump\n', DEPENDABOT_EMAIL),
            ('chore: actions bot commit\n', GHA_BOT_EMAIL),
            'feat: claude\n\nAgent: claude\n',
            'feat: codex\n\nAgent: codex\n',
            'feat: gemini\n\nAgent: gemini\n',
            'feat: opencode\n\nAgent: opencode\n',
            'feat: copilot\n\nAgent: copilot\n',
            'docs: manual\n\nAgent: none\n',
        )
        result = self.assert_pass(6, exempted=2, base=base, head=head, **defaults)
        self.assertNotIn(DEFAULT_HINT, result.stdout + result.stderr)

        # Unlisted bot email is NOT exempted and prints the generic default hint.
        base, head = self.commit_range(('feat: unlisted bot\n', OTHER_BOT_EMAIL))
        result = self.invoke(base=base, head=head, **defaults)
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn('has no trailer paragraph', result.stdout)
        self.assertIn(f"FAIL: one or more commits do not carry a valid '{DEFAULT_KEY}:' trailer.",
                      result.stdout)
        self.assertIn(f'      {DEFAULT_HINT}\n', result.stdout)

        # Explicit empty remediation-hint suppresses the default hint.
        result = self.invoke(base=base, head=head, key=DEFAULT_KEY, allowed=DEFAULT_ALLOWED,
                             exempt=DEFAULT_EXEMPT, hint='')
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertNotIn(DEFAULT_HINT, result.stdout)
        self.assertTrue(
            result.stdout.endswith(
                f"FAIL: one or more commits do not carry a valid '{DEFAULT_KEY}:' trailer.\n"
            ),
            result.stdout,
        )

        # A non-Agent trailer fails under the shipped defaults.
        base, head = self.commit_range('feat: wrong key\n\nTool: alpha\n')
        result = self.invoke(base=base, head=head, **defaults)
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("is missing required 'Agent: <value>' trailer", result.stdout)

    def test_custom_policy_uses_generic_default_hint(self):
        base, head = self.commit_range('feat: missing custom trailer\n')
        result = self.assert_fail('has no trailer paragraph', base=base, head=head,
                                  allowed='["alpha"]', hint=DEFAULT_HINT)
        self.assertEqual(result.stderr, '')
        self.assertEqual(result.stdout.splitlines(), [
            SELF_TEST_LINE,
            f"ERROR: commit {head[:12]} has no trailer paragraph; "
            f"missing required '{KEY}: <value>' trailer.",
            '',
            FAIL_LINE,
            '      Add exactly one trailer using the configured key and an allowed value '
            'in the final paragraph of each commit.',
        ])

    def test_invalid_policy_inputs_fail_closed(self):
        for bad_key in (None, '', '1Tool', '-Tool', 'Tool Key', 'Tool:x', 'Tool.*', 'Tool\nNext'):
            with self.subTest(bad_key=bad_key):
                self.assert_policy_refused(KEY_REFUSAL, key=bad_key)

        for bad_allowed in (None, '', 'not json', 'null', '[]', '{}', json.dumps(['']),
                            json.dumps([' alpha']), json.dumps(['alpha ']),
                            json.dumps(['two\nlines']), json.dumps(['cr\rline']),
                            json.dumps([1]), json.dumps('alpha'),
                            # Control characters anywhere: a NUL would be
                            # dropped by bash, so 'al\0pha' would allow 'alpha'.
                            json.dumps(['al\x00pha']), json.dumps(['al\tpha']),
                            json.dumps(['al\x7fpha']), json.dumps(['\x0balpha']),
                            # Unicode whitespace at either end.
                            json.dumps(['\u00a0alpha']), json.dumps(['alpha\u2003']),
                            # One document only: a second one escaped the checks.
                            '["alpha"] ["beta"]', '["alpha"]\n["beta"]',
                            '["alpha"] garbage'):
            with self.subTest(bad_allowed=bad_allowed):
                self.assert_policy_refused(ALLOWED_REFUSAL, allowed=bad_allowed)

        for bad_exempt in (None, '', 'not json', 'null', '{}', json.dumps(['']),
                           json.dumps(['two\nlines']), json.dumps(['a\rb']),
                           json.dumps(['a\x00b']), json.dumps(['a\tb']), json.dumps([1]),
                           # A second document once skipped validation, so
                           # its invalid expression passed unchecked.
                           '[] []', '["^x$"] ["("]'):
            with self.subTest(bad_exempt=bad_exempt):
                self.assert_policy_refused(EXEMPT_REFUSAL, exempt=bad_exempt)

        # An invalid ERE fails closed even when the commit range is empty, and
        # names the entry by its position.
        for exempt in (json.dumps(['(']), json.dumps(['^ok$', '[']), json.dumps(['?bot'])):
            with self.subTest(exempt=exempt):
                index = len(json.loads(exempt)) - 1
                self.assert_policy_refused(
                    f'exempt-author-email-patterns[{index}] is not a valid extended regular expression',
                    base=self.base, head=self.base, exempt=exempt)

        # Patterns that match the empty string are refused even on an empty
        # range.
        # '-*' starts with '-': without -e grep would read it as options, exit 2,
        # and report a malformed expression instead.
        for exempt in (['x*'], ['(bot)?'], ['()'], ['^$'], ['.*'], ['-*'],
                       ['^ok$', '^a@b$|()']):
            with self.subTest(exempt=exempt):
                self.assert_policy_refused(
                    f'exempt-author-email-patterns[{len(exempt) - 1}] matches the empty string',
                    base=self.base, head=self.base, exempt=json.dumps(exempt))
        # A trailing '|' is an empty alternative: GNU grep accepts it (and it
        # would match every address), BSD grep rejects it as malformed. Either
        # way it is refused.
        result = self.invoke(base=self.base, head=self.base, exempt=json.dumps(['^a@b$|']))
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertRegex(result.stderr, r'exempt-author-email-patterns\[0\] (matches the empty '
                                        r'string|is not a valid extended regular expression)')
        self.assertEqual(result.stdout, '')

    def test_grep_diagnostic_fails_even_on_empty_range(self):
        # A compiler diagnostic takes precedence over grep's no-match status.
        # The test double pins this on platforms whose grep returns 2.
        diagnostic = 'sample compiler diagnostic'
        with tempfile.TemporaryDirectory() as fixture_dir:
            grep = Path(fixture_dir) / 'grep'
            grep.write_text(f"#!/bin/sh\nprintf '%s\\n' '{diagnostic}' >&2\nexit 1\n")
            grep.chmod(0o755)
            with patch.dict(os.environ, PATH=f"{fixture_dir}{os.pathsep}{os.environ['PATH']}"):
                result = self.assert_policy_refused(
                    'exempt-author-email-patterns[0] is not a valid extended regular expression',
                    base=self.base, head=self.base, exempt=json.dumps(['^ok$']))
        self.assertNotIn(diagnostic, result.stderr)

    def test_rejected_trailer_text_stays_out_of_logs(self):
        marker = 'rejected-value-marker'
        base, head = self.commit_range(f'feat: invalid value\n\nTool: {marker}\n')
        result = self.assert_fail('has invalid trailer', base=base, head=head)
        self.assertNotIn(marker, result.stdout)
        self.assertNotIn(marker, result.stderr)

    def test_remediation_hint_normalizes_ascii_controls(self):
        # The remediation hint is caller text, printed under the failure: a
        # bare carriage return or a tab in it is printed as '?', newlines still
        # split it into indented lines.
        base, head = self.commit_range('fix: no trailer\n')
        result = self.invoke(base=base, head=head, raw=True,
                             hint='see docs\rhere\nsecond\tline')
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertNotIn(b'\r', result.stdout)
        self.assertIn(b'      see docs?here\n      second?line\n', result.stdout)


MG_FAIL = 'refusing to pass this merge group unscanned.'
PARENT = 'f' * 40


class MergeGroupBehaviorTest(unittest.TestCase):
    """The merge_group path: scans every commit from origin/<base> to the
    candidate head without calling the GitHub API."""

    @classmethod
    def setUpClass(cls):
        cls.temp = tempfile.TemporaryDirectory(prefix='pr-attribution-merge-group-')
        cls.addClassCleanup(cls.temp.cleanup)
        cls.root = Path(cls.temp.name) / 'repo'
        cls.root.mkdir()
        cls.shell = [step for step in action['runs']['steps'] if 'run' in step][0]['run']
        cls.git('init', '-q', '-b', 'main')
        # Landed history without trailers: origin/main..head never rescans it.
        cls.commit('test: landed base without trailer')
        cls.landed = cls.commit('test: landed tip without trailer')
        cls.git('update-ref', 'refs/remotes/origin/main', cls.landed)
        # Clean candidate: entry queued ahead + this PR's commit + bot commit.
        cls.commit('test: entry queued ahead\n\nTool: alpha\n')
        cls.commit('build(deps): queued bot bump\n', email=BOT_EMAIL)
        cls.clean_head = cls.commit('feat: queued change\n\nTool: beta\n')
        # Candidate whose queued-ahead entry lacks a trailer.
        cls.git('checkout', '-q', '--detach', cls.landed)
        cls.commit('test: dirty entry ahead without trailer')
        cls.dirty_ahead = cls.commit('feat: clean change on dirty entry\n\nTool: alpha\n')
        # Candidate whose own commit lacks a trailer.
        cls.git('checkout', '-q', '--detach', cls.landed)
        cls.dirty_own = cls.commit('feat: own dirty commit')

    @classmethod
    def git(cls, *args, email='dev@example.invalid'):
        return subprocess.check_output([
            'git', '-c', 'core.hooksPath=/dev/null', '-c', 'commit.gpgsign=false',
            '-c', 'user.name=Test', '-c', f'user.email={email}',
            '-C', str(cls.root), *args], text=True, stderr=subprocess.STDOUT).strip()

    @classmethod
    def commit(cls, message, email='dev@example.invalid'):
        msg_file = cls.root / '.git' / 'test-commit-msg'
        msg_file.write_bytes(message.encode('utf-8'))
        cls.git('commit', '--allow-empty', '--cleanup=verbatim', '-q', '-F', str(msg_file),
                email=email)
        return cls.git('rev-parse', 'HEAD')

    @staticmethod
    def ref(number=42, base='main', parent=PARENT):
        return f'refs/heads/gh-readonly-queue/{base}/pr-{number}-{parent}'

    def invoke(self, head=None, head_ref=None, base_ref='refs/heads/main'):
        env = dict(os.environ, EVENT_NAME='merge_group',
                   BASE_SHA='', HEAD_SHA='',
                   MG_HEAD_SHA=self.clean_head if head is None else head,
                   MG_HEAD_REF=self.ref() if head_ref is None else head_ref,
                   MG_BASE_REF=base_ref,
                   TRAILER_KEY=KEY, ALLOWED_VALUES=ALLOWED,
                   EXEMPT_AUTHOR_EMAIL_PATTERNS=EXEMPT, REMEDIATION_HINT='')
        args = ['bash', '--noprofile', '--norc', '-e', '-o', 'pipefail', '-c', self.shell]
        return subprocess.run(args, cwd=self.root, env=env, input='', text=True,
                              capture_output=True)

    def assert_refused(self, reason, **inputs):
        result = self.invoke(**inputs)
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn(reason, result.stderr)
        self.assertIn(MG_FAIL, result.stderr)
        self.assertNotIn('pr-attribution: OK', result.stdout)
        return result

    def test_clean_candidate_passes_and_ignores_landed_history(self):
        result = self.invoke()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn('merge group for pull request #42 (origin/main..', result.stdout)
        self.assertIn('pr-attribution: OK (2 commit(s) checked, 1 exempted)', result.stdout)

        # origin/main itself has no trailers; empty unlanded range passes.
        result = self.invoke(head=self.landed)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn('pr-attribution: OK (0 commit(s) checked, 0 exempted)', result.stdout)

    def test_missing_trailer_in_own_or_queued_ahead_commit_fails(self):
        for head in (self.dirty_own, self.dirty_ahead):
            with self.subTest(head=head):
                result = self.invoke(head=head)
                self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
                self.assertIn('has no trailer paragraph', result.stdout)
                self.assertIn(FAIL_LINE, result.stdout)

    def test_malformed_or_mismatched_refs_fail_closed(self):
        for head_ref in ['', 'refs/heads/main', self.ref()[len('refs/heads/'):],
                         'refs/heads/gh-readonly-queue/main/pr-42',
                         'refs/heads/gh-readonly-queue/main/pr-42-abc123',
                         'refs/heads/gh-readonly-queue/main/pr-42-' + 'F' * 40,
                         self.ref(number=0), self.ref(number='x'), self.ref(number='042')]:
            with self.subTest(head_ref=head_ref):
                self.assert_refused('unrecognised merge group head ref', head_ref=head_ref)
        self.assert_refused("does not target base 'main'", head_ref=self.ref(base='release'))

        for base_ref in ['', 'main', 'refs/tags/v2.0.0', 'refs/heads/']:
            with self.subTest(base_ref=base_ref):
                self.assert_refused('invalid merge group base ref', base_ref=base_ref)
        for head in ['', 'abc123', self.clean_head.upper(), self.clean_head + '0']:
            with self.subTest(head=head):
                self.assert_refused('invalid merge group head SHA', head=head)
        missing = '0123456789abcdef0123456789abcdef01234567'
        result = self.assert_refused('cannot scan the commit range origin/main..' + missing,
                                     head=missing)
        self.assertIn('cannot resolve head revision', result.stderr)

    def test_base_branch_with_slashes_and_missing_base(self):
        self.git('update-ref', 'refs/remotes/origin/release/1.x', self.landed)
        self.addCleanup(self.git, 'update-ref', '-d', 'refs/remotes/origin/release/1.x')
        result = self.invoke(base_ref='refs/heads/release/1.x',
                             head_ref=self.ref(base='release/1.x'))
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn('(origin/release/1.x..', result.stdout)

        result = self.assert_refused('cannot scan the commit range origin/release..',
                                     base_ref='refs/heads/release',
                                     head_ref=self.ref(base='release'))
        self.assertIn('cannot resolve base revision', result.stderr)


unittest.main(verbosity=2)
PY
