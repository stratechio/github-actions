#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

"${PYTHON:-python3}" - "$ROOT" <<'PY'
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

import yaml


raw = (Path(sys.argv.pop()) / 'setup-pnpm-node' / 'action.yml').read_text()
action = yaml.load(raw, Loader=yaml.BaseLoader)
preflight, pnpm, node, install = action['runs']['steps']


class SetupPnpmNodeTest(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.scratch = Path(scratch.name)
        self.workspace = self.scratch / 'checkout'
        self.workspace.mkdir()
        self.output = self.scratch / 'output'

    def project(self, directory, version='24'):
        project = self.workspace / directory
        project.mkdir(parents=True, exist_ok=True)
        (project / 'package.json').write_text('{}\n')
        (project / '.node-version').write_text(f'{version}\r\n')
        (project / 'pnpm-lock.yaml').write_text('lockfileVersion: "9.0"\n')
        return project

    def preflight(self, directory=None, install_value=None):
        return subprocess.run(
            ['bash', '-e', '-o', 'pipefail', '-c', preflight['run']],
            cwd=self.scratch, capture_output=True, text=True,
            env=dict(os.environ, GITHUB_WORKSPACE=str(self.workspace),
                     GITHUB_OUTPUT=str(self.output),
                     PROJECT_DIRECTORY=action['inputs']['working-directory']['default']
                     if directory is None else directory,
                     INSTALL=action['inputs']['install']['default']
                     if install_value is None else install_value),
        )

    def assert_rejected(self, result, detail):
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(detail, result.stderr)
        self.assertFalse(self.output.exists(), result)

    def test_wiring(self):
        self.assertEqual(action['runs']['using'], 'composite')
        self.assertEqual({name: (spec['required'], spec['default'])
                          for name, spec in action['inputs'].items()}, {
            'working-directory': ('false', '.'), 'install': ('false', 'true'),
        })
        self.assertEqual(preflight['id'], 'project')
        self.assertEqual(preflight['env'], {
            'PROJECT_DIRECTORY': '${{ inputs.working-directory }}',
            'INSTALL': '${{ inputs.install }}',
        })
        self.assertEqual(pnpm['with'], {
            'package_json_file': '${{ steps.project.outputs.package-json }}',
            'run_install': 'false', 'cache': 'false',
        })
        self.assertEqual(node['with'], {
            'node-version-file': '${{ steps.project.outputs.node-version-file }}',
            'cache': 'pnpm',
            'cache-dependency-path': '${{ steps.project.outputs.lockfile }}',
        })
        for step, dependency in ((pnpm, 'pnpm/action-setup'), (node, 'actions/setup-node')):
            self.assertRegex(step['uses'], rf'^{dependency}@[a-f0-9]{{40}}$')
            self.assertRegex(raw, rf'(?m)^\s*uses: {step["uses"]} # v\d+\.\d+\.\d+$')
        self.assertEqual(install['if'], "steps.project.outputs.install == 'true'")
        self.assertEqual(install['working-directory'], '${{ steps.project.outputs.directory }}')
        for step in (preflight, install):
            self.assertEqual(step['shell'], 'bash')
            self.assertNotIn('${{', step['run'])
        for step in (preflight, pnpm, node, install):
            self.assertNotIn('continue-on-error', step)
        self.assertNotIn('${{ secrets.', raw)

    def test_paths_and_install_defaults(self):
        for directory, install_value, expected_dir, expected_install, version in (
            (None, None, '.', 'true', '24'),
            ('./frontend app/', 'false', './frontend app', 'false', '22.12.0'),
        ):
            with self.subTest(directory=directory):
                self.project(expected_dir, version)
                result = self.preflight(directory, install_value)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(self.output.read_text().splitlines(), [
                    f'directory={expected_dir}',
                    f'package-json={expected_dir}/package.json',
                    f'node-version-file={expected_dir}/.node-version',
                    f'lockfile={expected_dir}/pnpm-lock.yaml',
                    f'install={expected_install}',
                ])
                self.output.unlink()

    def test_each_required_file_and_blank_node_version(self):
        self.project('.')  # A complete root must never mask missing nested inputs.
        for filename in ('package.json', '.node-version', 'pnpm-lock.yaml'):
            with self.subTest(filename=filename):
                project = self.project('frontend')
                (project / filename).unlink()
                self.assert_rejected(self.preflight('frontend', 'false'), filename)
        project = self.project('frontend')
        for contents in ('\t \r\n', '{}\n', '[]\n', 'tools.node = {}\n', '\u00a0\n', '22\n24\n'):
            (project / '.node-version').write_text(contents)
            self.assert_rejected(self.preflight('frontend'), '.node-version must contain a single')

    def test_invalid_install_and_directory(self):
        self.project('.')
        for value in ('', 'TRUE', 'yes', 'false\ninstall=true'):
            with self.subTest(install=value):
                self.assert_rejected(self.preflight(install_value=value), 'install must be')
        self.project('front[end]')
        for path in ('', str(self.workspace), 'front[end]', 'front\nend'):
            with self.subTest(directory=path):
                self.assert_rejected(self.preflight(path), 'working-directory must be')
        self.assert_rejected(self.preflight('missing'), 'working-directory does not exist')
        (self.workspace / 'link-out').symlink_to(self.scratch, target_is_directory=True)
        for path in ('..', 'link-out'):
            with self.subTest(directory=path):
                self.assert_rejected(self.preflight(path), 'inside GITHUB_WORKSPACE')

    def test_installer_propagates_pnpm_failure(self):
        project = self.project('frontend app')
        stub = self.scratch / 'pnpm'
        stub.write_text('#!/bin/bash\nprintf "%s\\n" "$PWD" "$@"\nexit 27\n')
        stub.chmod(0o755)
        result = subprocess.run(
            ['bash', '-e', '-o', 'pipefail', '-c', install['run']],
            cwd=project, capture_output=True, text=True,
            env=dict(os.environ, PATH=f'{self.scratch}:{os.environ["PATH"]}'),
        )
        self.assertEqual(result.returncode, 27, result.stderr)
        self.assertEqual(result.stdout.splitlines(), [str(project.resolve()), 'install', '--frozen-lockfile'])


unittest.main(verbosity=2)
PY
