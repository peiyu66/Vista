import contextlib
import io
from pathlib import Path
import unittest

from install_vista import DeviceCtl, PreflightError, Version, workflow

OLD = Version("1.0.2", "270")
NEW = Version("1.0.2", "271")
TARGET = ("b4e8064f-0000-4000-9000-000000000000", "00008112-0000000000000000")
APP = Path("synthetic.app")

class MockDevice:
    def __init__(self, readings, outcome="success"):
        self.calls = []
        self.readings = iter(readings)
        self.outcome = outcome

    def installed(self, target):
        assert target == TARGET
        self.calls.append("read")
        value = next(self.readings)
        if isinstance(value, Exception):
            raise value
        return value

    def install(self, target, app):
        assert target == TARGET and app == APP
        self.calls.append("install")
        return self.outcome

    def diagnostic(self, target):
        assert target == TARGET
        self.calls.append("diagnostic")

class InstallTests(unittest.TestCase):
    def run_workflow(self, mock, **kwargs):
        with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
            return workflow(mock, TARGET, APP, NEW, sleep=lambda _: None, **kwargs)

    def test_read_only_matches_or_mismatches(self):
        for installed, result in [(NEW, 0), (OLD, 3), (None, 3)]:
            with self.subTest(installed=installed):
                mock = MockDevice([installed])
                self.assertEqual(self.run_workflow(mock), result)
                self.assertEqual(mock.calls, ["read"])

    def test_success(self):
        mock = MockDevice([OLD, NEW])
        self.assertEqual(self.run_workflow(mock, apply=True), 0)
        self.assertEqual(mock.calls, ["read", "install", "read"])

    def test_already_installed_skips_install(self):
        mock = MockDevice([NEW])
        self.assertEqual(self.run_workflow(mock, apply=True), 0)
        self.assertEqual(mock.calls, ["read"])

    def test_timeout_but_later_read_confirms_installed(self):
        mock = MockDevice([OLD, OLD, NEW], "timeout")
        self.assertEqual(self.run_workflow(mock, apply=True), 0)
        self.assertEqual(mock.calls, ["read", "install", "read", "read"])

    def test_locked_error_is_only_diagnostic_after_readback(self):
        mock = MockDevice([OLD, OLD, OLD, OLD], "reported-lock")
        self.assertEqual(self.run_workflow(mock, apply=True), 4)
        self.assertEqual(mock.calls, ["read", "install", "read", "read", "read", "diagnostic"])

    def test_success_without_verified_readback_is_not_success(self):
        mock = MockDevice([OLD, *[PreflightError("unavailable")]*3])
        self.assertEqual(self.run_workflow(mock, apply=True), 4)
        self.assertEqual(mock.calls.count("install"), 1)

    def test_unknown_before_install_does_not_write(self):
        mock = MockDevice([PreflightError("unavailable")])
        with self.assertRaises(PreflightError):
            self.run_workflow(mock, apply=True)
        self.assertEqual(mock.calls, ["read"])

    def test_no_implicit_downgrade(self):
        higher = Version("1.0.2", "272")
        mock = MockDevice([higher])
        with self.assertRaises(PreflightError):
            self.run_workflow(mock, apply=True)
        self.assertEqual(mock.calls, ["read"])
        mock = MockDevice([higher, NEW])
        self.assertEqual(self.run_workflow(mock, apply=True, allow_downgrade=True), 0)

    def test_wrong_hardware_and_readback_identity_are_rejected(self):
        class FakeCtl(DeviceCtl):
            def run(self, args, timeout, *, read_json=False):
                return 0, "success", {
                    "devices": [{
                        "identifier": TARGET[0],
                        "hardwareProperties": {"udid": TARGET[1], "platform": "iOS"},
                        "connectionProperties": {"pairingState": "paired", "transportType": "localNetwork"},
                    }],
                    "deviceIdentifier": "other",
                    "apps": [],
                }
        ctl = FakeCtl(Path("."))
        with self.assertRaises(PreflightError):
            ctl.target(TARGET[1])
        with self.assertRaises(PreflightError):
            ctl.installed(TARGET)

if __name__ == "__main__":
    unittest.main()
