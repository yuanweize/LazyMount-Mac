"""No launchd operations, credentials or installed files."""
import importlib.util
import plistlib
from pathlib import Path
import tempfile
import zipfile
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location(
    "installer", Path(__file__).resolve().parents[1] / "native/scripts/install-runtime.py")
installer = importlib.util.module_from_spec(spec)
spec.loader.exec_module(installer)


class UpgradeTests(unittest.TestCase):
    def test_check_upgrade_runs_active_checks_without_replacement(self):
        with tempfile.TemporaryDirectory() as folder, patch.object(installer, "check_update") as check, \
                patch.object(installer, "verify_candidate_access") as access, \
                patch.object(installer, "runtime_status") as status, patch.object(installer, "stop_agent") as stop:
            home = Path(folder)
            (home / "Applications").mkdir(mode=0o700)
            path = home / "Library/LaunchAgents" / (installer.LABEL + ".plist")
            path.parent.mkdir(parents=True)
            installer.write_agent(path, installer.launch_agent(home, "a" * 64))
            status.return_value = dict(inProgress=0, checks=[dict(pending="idle")])
            access.return_value = 1
            with self.assertRaisesRegex(installer.InstallerError, "every required Rclone queue"):
                installer.main(home, "check-upgrade")
            stop.assert_not_called()
            check.reset_mock()
            access.reset_mock()
            access.return_value = 0
            installer.main(home, "check-upgrade")
            check.assert_called_once_with(home, None)
            access.assert_called_once_with(home, Path(installer.__file__).resolve().parents[1] / ".build/preview/LazyMount.app")
            status.return_value["inProgress"] = 1
            with self.assertRaisesRegex(installer.InstallerError, "pending operations"):
                installer.main(home, "check-upgrade")
            stop.assert_not_called()

    def test_foreground_authorization_accepts_managed_active_agent_without_stopping_it(self):
        with tempfile.TemporaryDirectory() as folder, patch.object(installer, "check_update") as check, \
                patch.object(installer, "verify_candidate_access") as access, patch.object(installer, "call") as call:
            home = Path(folder)
            path = home / "Library/LaunchAgents" / (installer.LABEL + ".plist")
            path.parent.mkdir(parents=True)
            installer.write_agent(path, installer.launch_agent(home, "a" * 64))
            original = path.read_bytes()
            installer.main(home, "authorize-upgrade")
            candidate = Path(installer.__file__).resolve().parents[1] / ".build/preview/LazyMount.app"
            check.assert_called_once_with(home, candidate, allow_menu=True)
            access.assert_called_once_with(home, candidate, authorize=True)
            self.assertEqual(path.read_bytes(), original)
            path.chmod(0o644)
            with self.assertRaises(installer.InstallerError):
                installer.main(home, "authorize-upgrade")
            access.assert_called_once()
            call.assert_not_called()

    def test_updates_reject_escape_and_symlinks(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            for name in ("LazyMount.app/../outside", "/tmp/outside", "Other.app/data", "LazyMount.app/link"):
                with zipfile.ZipFile(root / "package.zip", "w") as package:
                    entry = zipfile.ZipInfo(name)
                    if name.endswith("link"):
                        entry.external_attr = 0o120777 << 16
                    package.writestr(entry, "data")
                with self.assertRaises(installer.InstallerError):
                    installer.unpack_update(root / "package.zip", root)

    def test_update_swap_preserves_previous_and_rolls_back(self):
        with tempfile.TemporaryDirectory() as folder, patch.object(installer, "check_update"):
            home = Path(folder)
            app = home / "Applications/LazyMount.app"
            app.mkdir(parents=True)
            (app / "version").write_text("old")
            stage = home / "new.app"
            stage.mkdir()
            (stage / "version").write_text("new")
            receipt = app.parent / ".lazymount-rollback"
            installer.swap(home, stage, receipt, False)
            self.assertEqual((app / "version").read_text(), "new")
            installer.swap(home, app.parent / receipt.read_text() / "Previous.app", receipt, True)
            self.assertEqual((app / "version").read_text(), "old")
            self.assertFalse(receipt.exists())

    def test_failed_receipt_restores_original_before_bootstrap(self):
        with tempfile.TemporaryDirectory() as folder, patch.object(installer, "check_update"):
            home = Path(folder)
            app = home / "Applications/LazyMount.app"
            app.mkdir(parents=True)
            (app / "version").write_text("old")
            stage = home / "new.app"
            stage.mkdir()
            (stage / "version").write_text("new")
            receipt = app.parent / ".lazymount-rollback"
            receipt.mkdir()
            for rollback in (False, True):
                with self.assertRaises(OSError):
                    installer.swap(home, stage, receipt, rollback)
                self.assertEqual((app / "version").read_text(), "old")
                self.assertTrue(receipt.is_dir())

    def test_rollback_compares_numeric_builds_within_a_release(self):
        with tempfile.TemporaryDirectory() as folder, patch.object(installer, "check_update") as check, \
                patch.object(installer, "replace_update") as replace:
            home = Path(folder)
            apps = home / "Applications"
            current = apps / "LazyMount.app"
            prior = apps / ".lazymount-test/Previous.app"
            receipt = apps / ".lazymount-rollback"
            for app in (current, prior):
                (app / "Contents").mkdir(parents=True)
            apps.chmod(0o700)
            receipt.write_text(prior.parent.name)

            def metadata(app, release, build):
                (app / "Contents/Info.plist").write_bytes(plistlib.dumps(
                    dict(CFBundleShortVersionString=release, CFBundleVersion=build)))

            metadata(current, "4.1.0", "27")
            for release, build in [("4.1.0", "27"), ("4.1.0", "100"), ("4.2.0", "1"),
                                   ("4.1.0", "invalid"), ("4.1.0", "")]:
                with self.subTest(release=release, build=build), self.assertRaises(installer.InstallerError):
                    metadata(prior, release, build)
                    installer.staged_update(home, "rollback", "", "")
            check.assert_not_called()
            replace.assert_not_called()
            for release, build in [("4.1.0", "21"), ("4.1.0", "9"), ("4.0.0", "99")]:
                metadata(prior, release, build)
                installer.staged_update(home, "rollback", "", "")
                check.assert_called_once_with(home, prior, allow_menu=True)
                replace.assert_called_once_with(home, prior, receipt, rollback=True)
                check.reset_mock()
                replace.reset_mock()

    def test_candidate_preflight_requires_actual_access_and_idle(self):
        import json
        from subprocess import CompletedProcess
        with tempfile.TemporaryDirectory() as folder, patch.object(installer.subprocess, "run") as run:
            home = Path(folder)
            state = home / "Library/Application Support/LazyMount Native"
            state.mkdir(parents=True)
            mounts = [dict(id=dict(rawValue=k), backend=k) for k in ("smb", "rclone")]
            (state / "config.json").write_text(json.dumps(dict(mounts=mounts,
                profiles={k: dict(enabled=True) for k in ("smb", "rclone")})))
            def reply(**values):
                return CompletedProcess([], 0, json.dumps(values).encode())
            good = reply(production={})
            queue = dict(queued=0, uploads=0, errors=0, cacheFull=False)
            sample = dict(dirtyWrites="idle", presence="mounted", failure="none", transfers=queue)
            for rclone in (good, reply(production=dict(error="unsupported"))):
                run.side_effect = [good, rclone, reply(observation=sample)]
                self.assertEqual(installer.verify_candidate_access(home, home), 1)
            run.side_effect = [good, good, reply(observation=dict(presence="absent"))]
            with self.assertRaisesRegex(installer.InstallerError, "Rclone is offline"):
                installer.verify_candidate_access(home, home)
            # An installed worker that lost its credential cannot restore the
            # mount. With no writer alive, the candidate may take over.
            offline = reply(observation=dict(presence="absent", failure="none", dirtyWrites="idle", handles="idle"))
            def processes(*lines):
                return CompletedProcess([], 0, "\n".join(lines).encode())
            run.side_effect = [good, good, offline, processes("/usr/bin/login -pf user", "/bin/zsh")]
            self.assertEqual(installer.verify_candidate_access(home, home), 0)
            run.side_effect = [good, good, offline, processes("/usr/local/bin/rclone mount remote: /tmp/x")]
            with self.assertRaisesRegex(installer.InstallerError, "unconfirmed writes"):
                installer.verify_candidate_access(home, home)
            for field, value in (("dirtyWrites", "unknown"), ("handles", "open"), ("failure", "transport")):
                run.side_effect = [good, good, reply(observation={**dict(presence="absent", failure="none",
                    dirtyWrites="idle", handles="idle"), field: value})]
                with self.assertRaisesRegex(installer.InstallerError, "unconfirmed writes"):
                    installer.verify_candidate_access(home, home)
            denied = reply(production=dict(error="authenticationUnavailable"))
            approval = reply(production=dict(error="keychainAuthorizationRequired"))
            run.reset_mock()
            run.side_effect = [approval, good, good, approval, good, good, reply(observation=sample)]
            installer.verify_candidate_access(home, home, authorize=True)
            self.assertEqual([next(iter(json.loads(call.kwargs["input"]))) for call in run.call_args_list],
                             ["credentialAvailability", "authorizeExisting", "credentialAvailability",
                              "credentialAvailability", "authorizeExisting", "credentialAvailability", "productionRead"])
            run.reset_mock()
            run.side_effect = [denied]
            with self.assertRaises(installer.InstallerError):
                installer.verify_candidate_access(home, home, authorize=True)
            run.assert_called_once()
            run.side_effect = [approval, good, denied]
            with self.assertRaises(installer.InstallerError):
                installer.verify_candidate_access(home, home, authorize=True)
            run.side_effect = [approval]
            with self.assertRaisesRegex(installer.InstallerError, "user-approved Keychain grant"):
                installer.verify_candidate_access(home, home)
            run.side_effect = [denied]
            with self.assertRaisesRegex(installer.InstallerError, "cannot read the saved SMB credential"):
                installer.verify_candidate_access(home, home)
            for answers in ([reply(production=dict(error="authenticationUnavailable"))],
                            [good, good, reply(observation={**sample, "transfers": None})],
                            [good, good, reply(observation={**sample, "dirtyWrites": "unknown"})],
                            [good, good, reply(observation={**sample, "transfers": {**queue, "queued": 1}})]):
                run.side_effect = answers
                with self.assertRaises(installer.InstallerError):
                    installer.verify_candidate_access(home, home)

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
        for value in [{}, [], {**queue, "queued": False}, *[{**queue, field: 1} for field in queue]]:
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
