"""Portable presentation regressions; native controls run separately on Windows."""
import os
from pathlib import Path
import shutil
import subprocess
import sys
import unittest

POWERSHELL = os.environ.get('GMSSH_TEST_POWERSHELL') or shutil.which(
    'powershell.exe' if sys.platform == 'win32' else 'pwsh'
)


class ControllerUITests(unittest.TestCase):
    @unittest.skipUnless(POWERSHELL, 'PowerShell is required for the presentation state checks')
    def test_controller_editing_uses_synthetic_requests(self):
        result = subprocess.run(
            [POWERSHELL, '-NoProfile', '-NonInteractive', '-File', str(Path(__file__).with_name('windows-controller-ui-checks.ps1'))],
            env={key: value for key, value in os.environ.items() if key.upper() != 'PSMODULEPATH'},
            capture_output=True, text=True, errors='replace', timeout=30,
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn('PASS:', result.stdout)

    @unittest.skipUnless(sys.platform == 'win32', 'Windows Forms requires Windows')
    def test_native_controls_with_synthetic_data(self):
        result = subprocess.run(
            ['powershell.exe', '-NoProfile', '-NonInteractive', '-STA', '-File',
             str(Path(__file__).with_name('windows-controller-ui-preview.ps1')), '-CheckOnly'],
            env={key: value for key, value in os.environ.items() if key.upper() != 'PSMODULEPATH'},
            capture_output=True, text=True, errors='replace', timeout=45,
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn('PASS:', result.stdout)
