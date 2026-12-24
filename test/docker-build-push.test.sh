#!/usr/bin/env bash
# Check the Docker composite wiring and execute its actual validation steps.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "$BASH_SOURCE")" && pwd)"
PYTHON="${PYTHON:-python3}"

"$PYTHON" - "$SCRIPT_DIR/../docker-build-push/action.yml" <<'PY'
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import unittest

import yaml

raw = Path(sys.argv.pop()).read_text()
action = yaml.load(raw, Loader=yaml.BaseLoader)
steps = {step['id']: step for step in action['runs']['steps']}


def expr(value):
    return '${{ ' + value + ' }}'


class WiringTest(unittest.TestCase):
    def test_composite_inputs_and_outputs(self):
        self.assertEqual(action['name'], 'docker-build-push')
        self.assertEqual(action['runs']['using'], 'composite')
        inputs = action['inputs']
        self.assertEqual(inputs['push']['required'], 'true')
        self.assertNotIn('default', inputs['push'])
        self.assertEqual({name: spec.get('default') for name, spec in inputs.items()}, {
            'push': None, 'checkout': 'true', 'context': '.', 'file': 'Dockerfile',
            'image': 'ghcr.io/' + expr('github.repository'), 'token': expr('github.token'),
            'cache-mode': 'max',
        })
        self.assertEqual({name: spec['value'] for name, spec in action['outputs'].items()}, {
            'tags': expr('steps.metadata.outputs.tags'),
            'digest': expr("inputs.push == 'true' && steps.build.outputs.digest || ''"),
        })

    def test_step_order_conditions_and_pins(self):
        self.assertEqual([step['id'] for step in action['runs']['steps']],
                         ['validate', 'checkout', 'source', 'buildx', 'login', 'metadata', 'build'])
        for step in steps.values():
            self.assertNotIn('continue-on-error', step)
        expected_actions = {'checkout': 'actions/checkout', 'buildx': 'docker/setup-buildx-action',
                            'login': 'docker/login-action', 'metadata': 'docker/metadata-action',
                            'build': 'docker/build-push-action'}
        for step_id, name in expected_actions.items():
            with self.subTest(step=step_id):
                uses = steps[step_id]['uses']
                self.assertRegex(uses, rf'^{re.escape(name)}@[0-9a-f]{{40}}$')
                self.assertRegex(raw, rf'(?m)^ +uses: {re.escape(uses)} # v\d+\.\d+\.\d+$')
        self.assertEqual(
            {name: step['if'] for name, step in steps.items() if 'if' in step},
            {'checkout': expr("inputs.checkout == 'true'"),
             'login': expr("inputs.push == 'true'"), 'metadata': expr("inputs.push == 'true'")},
        )
        self.assertEqual(steps['checkout']['with']['persist-credentials'], 'false')
        self.assertEqual(steps['login']['with'],
                         {'registry': 'ghcr.io', 'username': expr('github.actor'),
                          'password': expr('inputs.token')})
        self.assertNotIn('${{ secrets.', raw)

    def test_shell_variables_and_build_wiring(self):
        source_env = {'PUSH': expr('inputs.push'), 'BUILD_CONTEXT': expr('inputs.context'),
                      'DOCKERFILE': expr('inputs.file')}
        for step_id, env in (
            ('validate', dict(source_env, CHECKOUT=expr('inputs.checkout'),
                              IMAGE=expr('inputs.image'), CACHE_MODE=expr('inputs.cache-mode'))),
            ('source', dict(source_env, DEFAULT_BRANCH=expr('github.event.repository.default_branch'))),
        ):
            step = steps[step_id]
            self.assertEqual(step['shell'], 'bash')
            self.assertEqual(step['env'], env)
            self.assertNotIn('${{', step['run'])

        metadata = steps['metadata']['with']
        self.assertEqual(metadata['images'], expr('inputs.image'))
        self.assertEqual(metadata['tags'].splitlines(), [
            'type=sha,prefix=sha-,format=short',
            'type=raw,value=latest,enable=' + expr('steps.source.outputs.latest'),
        ])
        self.assertEqual(steps['build']['with'], {
            'builder': expr('steps.buildx.outputs.name'),
            'context': expr('steps.source.outputs.context'), 'file': expr('steps.source.outputs.file'),
            'push': expr('inputs.push'),
            'tags': expr('steps.metadata.outputs.tags'), 'labels': expr('steps.metadata.outputs.labels'),
            'cache-from': 'type=gha', 'cache-to': 'type=gha,mode=' + expr('inputs.cache-mode'),
        })


class BehaviorTest(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix='docker-build-push-')
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name).resolve()
        self.workspace = self.root / 'workspace'
        self.workspace.mkdir()
        self.output = self.root / 'output'
        self.env = {'PATH': os.environ.get('PATH', os.defpath), 'GIT_CONFIG_GLOBAL': os.devnull,
                    'GIT_CONFIG_SYSTEM': os.devnull, 'GITHUB_WORKSPACE': str(self.workspace),
                    'GITHUB_OUTPUT': str(self.output), 'GITHUB_SHA': '0' * 40, 'PUSH': 'false',
                    'CHECKOUT': 'true', 'BUILD_CONTEXT': '.', 'DOCKERFILE': 'Dockerfile',
                    'IMAGE': 'ghcr.io/Example/Repository', 'CACHE_MODE': 'max'}

    def run_step(self, step, *, reject=None, marker=None, **overrides):
        result = subprocess.run(
            ['bash', '--noprofile', '--norc', '-eo', 'pipefail', '-c', steps[step]['run']],
            env=self.env | overrides, cwd=self.workspace, capture_output=True, text=True,
        )
        log = result.stdout + result.stderr
        if reject is None:
            self.assertEqual(result.returncode, 0, log)
        else:
            self.assertNotEqual(result.returncode, 0, log)
            self.assertIn(reject, log.lower())
            if marker is not None:
                self.assertNotIn(marker, log)

    def commit(self, directory, message):
        git = ['git', '-c', 'user.name=Test', '-c', 'user.email=test@example.invalid',
               '-c', 'core.hooksPath=/dev/null', '-c', 'commit.gpgSign=false']
        for args in (['init', '-q'], ['commit', '-qm', message, '--allow-empty']):
            subprocess.run(git + args, env=self.env, cwd=directory, check=True)
        return subprocess.check_output(git + ['rev-parse', 'HEAD'], env=self.env,
                                       cwd=directory, text=True).strip()

    def test_validate_modes_and_overrides(self):
        for inputs in ({}, {'PUSH': 'true'}, {'CHECKOUT': 'false', 'BUILD_CONTEXT': 'site context',
                                             'DOCKERFILE': 'docker/Containerfile', 'CACHE_MODE': 'min',
                                             'IMAGE': ''}):
            with self.subTest(inputs=inputs):
                self.run_step('validate', **inputs)

    def test_validate_rejects_bad_inputs_without_echoing_multiline_values(self):
        marker = 'DO_NOT_ECHO_TEST_VALUE'
        for name, field, values in (
            ('PUSH', 'push', ('', 'TRUE', 'False', 'yes')),
            ('CHECKOUT', 'checkout', ('', 'TRUE', 'false ')),
            ('CACHE_MODE', 'cache-mode', ('', 'MAX', 'max,ignore-error=true')),
            ('BUILD_CONTEXT', 'context', ('', '/tmp', 'https://example.invalid/repo',
                                          '{{defaultContext}}', f'.\n{marker}')),
            ('DOCKERFILE', 'file', ('', '/tmp/Dockerfile', f'Dockerfile\n{marker}')),
            ('IMAGE', 'image', ('', 'example.invalid/org/image', 'ghcr.io/org/image:latest',
                                'ghcr.io/org/image@sha256:abc', 'ghcr.io/org/a,ghcr.io/org/b',
                                f'ghcr.io/org/image\n{marker}')),
        ):
            for value in values:
                with self.subTest(name=name, value=value):
                    self.run_step('validate', reject=field, marker=marker,
                                  **({'PUSH': 'true'} | {name: value}))

    def test_source_forwards_existing_workspace_paths(self):
        context = self.workspace / 'site context'
        context.mkdir()
        (context / 'nested').mkdir()
        (self.workspace / 'link').symlink_to(context / 'nested', target_is_directory=True)
        dockerfile = context / 'Custom Dockerfile'
        (context / 'Dockerfile').write_text('FROM scratch\n')
        dockerfile.symlink_to('Dockerfile')
        self.run_step('source', BUILD_CONTEXT=context.name, DOCKERFILE=f'link/../{dockerfile.name}')
        self.assertEqual(dict(line.split('=', 1) for line in self.output.read_text().splitlines()),
                         {'context': str(context), 'file': str(dockerfile)})

    def test_source_rejects_missing_and_escaping_paths(self):
        self.run_step('source', BUILD_CONTEXT='absent', reject='context')
        self.run_step('source', reject='file')
        (self.workspace / 'Dockerfile').touch()
        (self.workspace / 'Dockerfile\n').touch()
        (self.workspace / 'linebreak').symlink_to('Dockerfile\n')
        self.run_step('source', DOCKERFILE='linebreak', reject='file')
        # Without its own LC_ALL, the step misses some of these in a UTF-8 locale:
        # both with Bash 3.2 on macOS, only U+202F with Bash 5 and glibc.
        for space in ('\u00a0', '\u202f'):
            (self.workspace / f'Dockerfile{space}').touch()
            (self.workspace / f'site{space}').mkdir()
            for locale in ('C', 'C.UTF-8'):
                with self.subTest(space=ascii(space), locale=locale):
                    self.run_step('source', DOCKERFILE=f'Dockerfile{space}', LC_ALL=locale, reject='file')
                    self.run_step('source', BUILD_CONTEXT=f'site{space}', LC_ALL=locale, reject='context')
        (self.workspace / 'site {{name}}').mkdir()
        (self.workspace / 'template').symlink_to('site {{name}}', target_is_directory=True)
        self.run_step('source', BUILD_CONTEXT='template', reject='context')
        outside = self.root / 'outside-dockerfile'
        outside.touch()
        (self.workspace / 'outside').symlink_to(outside)
        self.run_step('source', DOCKERFILE='outside', reject='file')
        (self.workspace / 'escape').symlink_to(self.root, target_is_directory=True)
        self.run_step('source', BUILD_CONTEXT='escape', reject='context')
        self.assertFalse(self.output.exists(), 'invalid paths emitted build outputs')

    def test_publish_requires_a_checkout_at_the_event_sha(self):
        (self.workspace / 'Dockerfile').touch()
        self.run_step('source', PUSH='true', reject='workflow sha')
        head = self.commit(self.workspace, 'Fixture')
        self.run_step('source', PUSH='true', reject='workflow sha')
        self.assertFalse(self.output.exists(), 'a mismatched source emitted build outputs')
        for ref, branch, latest in (
            ('refs/heads/trunk', 'trunk', 'true'), ('refs/heads/Trunk', 'trunk', 'false'),
            ('refs/heads/topic', 'trunk', 'false'), ('refs/tags/trunk', 'trunk', 'false'),
            ('refs/heads/trunk', '', 'false'),
        ):
            with self.subTest(ref=ref, branch=branch):
                self.output.unlink(missing_ok=True)
                self.run_step('source', PUSH='true', GITHUB_SHA=head, GITHUB_REF=ref, DEFAULT_BRANCH=branch)
                self.assertIn(f'latest={latest}', self.output.read_text().splitlines())

    def test_publish_checks_the_repository_that_holds_the_context(self):
        (self.workspace / 'Dockerfile').touch()
        nested = self.workspace / 'nested'
        nested.mkdir()
        head = self.commit(self.workspace, 'Workspace')
        self.assertNotEqual(self.commit(nested, 'Nested'), head)
        self.run_step('source', PUSH='true', BUILD_CONTEXT='nested', GITHUB_SHA=head, reject='workflow sha')
        self.assertFalse(self.output.exists(), 'a mismatched nested source emitted build outputs')


unittest.main(verbosity=2)
PY
