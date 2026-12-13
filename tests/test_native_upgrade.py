"""No launchd operations, credentials or installed files."""
import importlib.util
from pathlib import Path
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location(
    "installer", Path(__file__).resolve().parents[1] / "native/scripts/install-runtime.py")
installer = importlib.util.module_from_spec(spec)
spec.loader.exec_module(installer)


class UpgradeTests(unittest.TestCase):
    def test_idle_only(self):
        queue = dict(uploads=0, queued=0, errors=0, cacheFull=False)
        check = dict(pending="idle", transfers=queue)
        status = dict(inProgress=0, checks=[check])
        installer.require_idle(status, True)
        installer.require_idle(dict(inProgress=0, checks=[]), False)
        for override in [dict(inProgress=1), dict(checks=[]), dict(checks=[{}]),
                         dict(checks=[dict(pending="active")]), dict(checks=[dict(pending="unknown")])]:
            with self.assertRaises(installer.InstallerError):
                installer.require_idle({**status, **override}, True)
        for value in [{}, *[{**queue, field: 1} for field in queue]]:
            check["transfers"] = value
            with self.assertRaises(installer.InstallerError):
                installer.require_idle(status, True)

    def test_active_restart_waits_for_previous_inventory(self):
        responses = [installer.InstallerError("starting"), {"checks": []},
                     {"checks": [{}]}, {"checks": [{}, {}, {}]}]
        with patch.object(installer, "runtime_status", side_effect=responses), \
                patch.object(installer.time, "sleep") as sleep:
            self.assertEqual(installer.wait_ready(None, True, 3), responses[-1])
            self.assertEqual(sleep.call_count, 3)

    def test_observer_can_start_without_mounts(self):
        with patch.object(installer, "runtime_status", return_value={"checks": []}):
            self.assertEqual(installer.wait_ready(None), {"checks": []})

    def test_incomplete_restart_times_out_without_more_actions(self):
        with patch.object(installer, "runtime_status", return_value={"checks": []}), \
                patch.object(installer.time, "monotonic", side_effect=[0, 1, 66]), \
                patch.object(installer.time, "sleep"):
            with self.assertRaises(installer.InstallerError):
                installer.wait_ready(None, True, 3)
