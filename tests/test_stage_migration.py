"""Local configuration transaction tests without any live storage access."""
import importlib.util
import json
from pathlib import Path
import tempfile
import unittest

SOURCE = Path(__file__).resolve().parents[1] / 'native/scripts/stage-migration.py'
module_spec = importlib.util.spec_from_file_location('stage_migration', SOURCE)
migration = importlib.util.module_from_spec(module_spec)
module_spec.loader.exec_module(migration)


class StageMigrationTests(unittest.TestCase):
    def test_exact_arguments_extract_paths_and_keep_order(self):
        args = ['--volname', 'Data with spaces', '--config=/tmp/settings', '--cache-dir', '/tmp/cache',
                '--vfs-cache-mode', 'full', '--exclude', 'Private downloads/**', '--async-read=false']
        safe, paths = migration.operational_arguments(args)
        self.assertEqual(paths, {'--config': '/tmp/settings', '--cache-dir': '/tmp/cache'})
        self.assertEqual(safe, ['--volname', 'Data with spaces', '--vfs-cache-mode', 'full',
                                '--exclude', 'Private downloads/**', '--async-read=false'])
        with self.assertRaises(migration.Blocked):
            migration.operational_arguments(['--rc-no-auth'])
        with self.assertRaises(migration.Blocked):
            migration.operational_arguments(['--config=/tmp/a', '--config=/tmp/b'])

    def test_conflict_cannot_replace_saved_config(self):
        with tempfile.TemporaryDirectory() as temporary:
            path = Path(temporary) / 'config.json'
            old = {'schemaVersion': 1, 'mounts': []}
            new = {'schemaVersion': 2, 'mounts': [], 'profiles': {}}
            self.assertTrue(migration.write_atomic_configuration(path, old, None))
            self.assertEqual(path.stat().st_mode & 0o777, 0o600)
            altered = {'schemaVersion': 1, 'mounts': [
                {'id': {'rawValue': 'test'}, 'dependencies': []}
            ]}
            # A user or writer not honoring the lock can change a config
            # while the migration runs. The later check still detects drift.
            path.write_text(json.dumps(altered))
            with self.assertRaisesRegex(migration.Blocked, 'changed during migration'):
                migration.write_atomic_configuration(path, new, old)
            self.assertEqual(json.loads(path.read_text()), altered)
            path.write_text(json.dumps(old))
            self.assertTrue(migration.write_atomic_configuration(path, new, old))
            self.assertFalse(migration.write_atomic_configuration(path, new, new))

    def test_legacy_parser_does_not_execute_expansion(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            defaults = root / 'mount_manager.sh'
            defaults.write_text('SMB_IP="localhost"\nRCLONE_ENABLED="false"\n')
            local = root / 'mount_manager.local.sh'
            side_effect = root / 'must-not-exist'
            local.write_text('SMB_IP="$(touch ' + str(side_effect) + ')"\n')
            with self.assertRaises(migration.Blocked):
                migration.parse_config(defaults, local, root, '')
            self.assertFalse(side_effect.exists())

    def test_snapshot_is_reused_and_corruption_blocks(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            source = root / 'legacy.sh'
            source.write_text('#!/bin/bash\n')
            source.chmod(0o755)
            destination = root / 'snapshots'
            destination.mkdir(mode=0o700)
            original = migration.ensure_snapshot(destination, [source], None, {})
            self.assertFalse(original)
            snapshots = list(destination.iterdir())
            self.assertEqual(len(snapshots), 1)
            self.assertTrue(migration.ensure_snapshot(destination, [source], None, {}))
            self.assertEqual(list(destination.iterdir()), snapshots)
            (snapshots[0] / 'legacy.sh').write_text('unexpected change')
            with self.assertRaisesRegex(migration.Blocked, 'failed verification'):
                migration.ensure_snapshot(destination, [source], None, {})
