"""No launchd operations, credentials or installed files."""
import importlib.util
from pathlib import Path
import unittest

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
