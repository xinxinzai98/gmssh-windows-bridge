import os
import subprocess
import sys
import unittest
from pathlib import Path
from unittest.mock import patch


def windows_powershell_env():
    # Actions starts Python from pwsh. Its PSModulePath can hide the 5.1 modules
    # from an indirect powershell.exe child; let that host build its own defaults.
    return {key: value for key, value in os.environ.items() if key.upper() != 'PSMODULEPATH'}


class PowerShellEnvironmentTests(unittest.TestCase):
    def test_only_inherited_module_path_is_removed_without_mutating_parent(self):
        for key in ('PSModulePath', 'PSMODULEPATH'):
            inherited = {key: 'synthetic-pwsh7-only-modules', 'SYSTEMROOT': 'C:\\Windows',
                         'PATH': 'synthetic-system-path', 'TEMP': 'synthetic-temp'}
            with self.subTest(key=key), patch.dict(os.environ, inherited, clear=True):
                parent = dict(os.environ)
                self.assertEqual(windows_powershell_env(), {name: value for name, value in inherited.items() if name != key})
                self.assertEqual(dict(os.environ), parent)


@unittest.skipUnless(sys.platform == 'win32', 'native Windows argument parser required')
class WindowsSetupTests(unittest.TestCase):
    def setUp(self):
        self.env = windows_powershell_env()

    def test_windows_powershell_loads_native_hash_and_credential_modules(self):
        command = ("$ErrorActionPreference='Stop'; "
                   "if ($PSVersionTable.PSEdition -cne 'Desktop') { throw 'Windows PowerShell required' }; "
                   "Get-Command Get-FileHash,ConvertTo-SecureString -ErrorAction Stop | Out-Null; "
                   "'PASS: native Windows PowerShell modules'")
        result = subprocess.run(['powershell.exe', '-NoProfile', '-NonInteractive', '-Command', command],
                                env=self.env, capture_output=True, text=True, timeout=30)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('PASS:', result.stdout)

    def test_managed_account_preserves_services_and_recovers_only_owned_resources(self):
        script = Path(__file__).with_name('windows-managed-preserve-checks.ps1')
        result = subprocess.run(['powershell.exe', '-NoProfile', '-ExecutionPolicy', 'RemoteSigned', '-File', str(script)],
                                env=self.env, capture_output=True, text=True, timeout=45)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('PASS:', result.stdout)

    def test_uninstall_and_reinstall_preserve_original_services_and_private_state(self):
        script = Path(__file__).with_name('windows-uninstall-checks.ps1')
        result = subprocess.run(['powershell.exe', '-NoProfile', '-File', str(script)],
                                env=self.env, capture_output=True, text=True, timeout=45)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('PASS:', result.stdout)

    def test_credential_feedback_distinguishes_success_failure_and_cancel(self):
        script = Path(__file__).with_name('windows-credential-feedback-checks.ps1')
        result = subprocess.run(['powershell.exe', '-NoProfile', '-File', str(script)],
                                env=self.env, capture_output=True, text=True, timeout=30)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('PASS:', result.stdout)

    def test_preserved_services_and_actions_without_service_changes(self):
        script = Path(__file__).with_name('windows-existing-checks.ps1')
        result = subprocess.run(['powershell.exe', '-NoProfile', '-File', str(script)],
                                env=self.env, capture_output=True, text=True, timeout=30)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('PASS:', result.stdout)

    def test_ipv6_source_rules_and_metadata_rollback_without_system_changes(self):
        script = Path(__file__).with_name('windows-ipv6-access-checks.ps1')
        result = subprocess.run(['powershell.exe', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', str(script)],
                                env=self.env, capture_output=True, text=True, timeout=30)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('PASS:', result.stdout)

    def test_ping_rule_ownership_rollback_and_ipv6_exports_without_system_changes(self):
        script = Path(__file__).with_name('windows-network-checks.ps1')
        result = subprocess.run(['powershell.exe', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', str(script)],
                                env=self.env, capture_output=True, text=True, timeout=30)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('PASS:', result.stdout)

    def test_connection_code_guards_without_changing_system_settings(self):
        script = Path(__file__).with_name('windows-connect-checks.ps1')
        result = subprocess.run(['powershell.exe', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', str(script)],
                                env=self.env, capture_output=True, text=True, timeout=30)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('PASS:', result.stdout)

    def test_upgrade_and_rollback_touch_only_temporary_fixture_files(self):
        script = Path(__file__).with_name('windows-maintenance-checks.ps1')
        result = subprocess.run(['powershell.exe', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', str(script)],
                                env=self.env, capture_output=True, text=True, timeout=30)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('PASS:', result.stdout)

    def test_runtime_download_without_real_network_or_installation(self):
        script = Path(__file__).with_name('windows-runtime-checks.ps1')
        result = subprocess.run(['powershell.exe', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', str(script)],
                                env=self.env, capture_output=True, text=True, timeout=30)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('PASS:', result.stdout)

    def test_preflight_and_readiness_without_changing_system_settings(self):
        script = Path(__file__).with_name('windows-setup-checks.ps1')
        result = subprocess.run(['powershell.exe', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', str(script)],
                                env=self.env, capture_output=True, text=True, timeout=30)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('PASS:', result.stdout)

    def test_password_arguments_roundtrip_without_changing_settings(self):
        script = Path(__file__).resolve().parents[1] / 'gmssh_windows_bridge/setup-desktop.ps1'
        result = subprocess.run(['powershell.exe', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', str(script), '-SelfTest'],
                                env=self.env, capture_output=True, text=True, timeout=30)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('PASS:', result.stdout)
