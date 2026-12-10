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
            [POWERSHELL, '-NoProfile', '-File', str(Path(__file__).with_name('windows-controller-ui-checks.ps1'))],
            capture_output=True, text=True, timeout=30,
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn('PASS:', result.stdout)

    @unittest.skipUnless(sys.platform == 'win32', 'Windows Forms requires Windows')
    def test_native_controls_with_synthetic_data(self):
        result = subprocess.run(
            ['powershell.exe', '-NoProfile', '-STA', '-File',
             str(Path(__file__).with_name('windows-controller-ui-preview.ps1')), '-CheckOnly'],
            capture_output=True, text=True, timeout=45,
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn('PASS:', result.stdout)
