"""Verify that read-only legacy evidence cannot authorize a production handoff."""
import importlib.util
from pathlib import Path
import tempfile
import unittest


SOURCE = Path(__file__).resolve().parents[1] / 'native/scripts/audit-legacy-rclone.py'
MODULE = importlib.util.spec_from_file_location('legacy_rclone_audit', SOURCE)
audit = importlib.util.module_from_spec(MODULE)
MODULE.loader.exec_module(audit)


class LegacyRcloneAuditTests(unittest.TestCase):
    def test_exact_v1721_defaults_and_runtime_mode_remain_separate(self):
        explicit = audit.requested_cache_policy(
            ['--vfs-cache-mode=full', '--vfs-write-back', '2m10s'],
            {'HOME': '/private/here', 'RCLONE_CACHE_DIR': '/private/fixture'}, {'--cache-dir': '/private/other'},
            'rclone v1.72.1')
        self.assertEqual(explicit, dict(requestedMode='full', writeBackDelay='2m10s', cachePathSource='commandLine',
                                        requestedDiskWriteCache=True, effectiveLiveMode='unverified'))
        implied = audit.requested_cache_policy([], {'HOME': '/private/here'}, {}, 'rclone v1.72.1')
        self.assertEqual(implied['requestedMode'], 'off')
        self.assertEqual(implied['writeBackDelay'], '5s')
        self.assertEqual(implied['cachePathSource'], 'platformDefaultFromProcessHome')
        self.assertEqual(audit.requested_cache_policy([], {}, {}, 'rclone v1.99.0')['requestedMode'], 'unknown')
        with self.assertRaises(audit.migration.Blocked):
            audit.requested_cache_policy(['--vfs-cache-mode', 'full', '--vfs-cache-mode=writes'], {}, {},
                                         'rclone v1.72.1')

    def test_no_handles_and_empty_cache_do_not_authorize_handoff(self):
        sample = dict(cacheScanComplete=True, filesystemHandles=0, openCacheDescriptors=0, dirtyMetadata=0,
                      dataWithoutMetadata=0, metadataWithoutData=0)
        logs = dict(state='boundedMatchingVnodeTail', cacheInitializationFailureSeen=False, failedUploadSeen=False)
        reasons = audit.handoff_blockers([sample] * 2, True, False, {'requestedDiskWriteCache': True}, logs)
        self.assertEqual(reasons, ['liveUploadQueueUnattributed', 'supervisorInhibitionUnverified'])
        sample.update(cacheScanComplete=False, openCacheDescriptors=None, dirtyMetadata=1)
        logs.update(state='noMatchingReadableLogVnode')
        reasons = audit.handoff_blockers([sample] * 2, False, True, {'requestedDiskWriteCache': True}, logs)
        self.assertIn('requestedDiskWriteCacheCannotBeReconciled', reasons)
        self.assertIn('orphanedSupervisorMustBeAccountedFor', reasons)
        self.assertIn('filesystemOrCacheHandleInspectionUnavailable', reasons)
        self.assertIn('dirtyOrUnpairedCacheEntries', reasons)
        self.assertIn('currentRcloneLogVnodeUnavailable', reasons)

    def test_metadata_scan_flags_inaccessible_aliases_and_dirty_items(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory).resolve()
            (root / 'nested').mkdir(mode=0o700)
            (root / 'nested' / 'object').write_text('{"Dirty":true}')
            scan = audit.inspect_tree(root, metadata=True)
            self.assertTrue(scan['complete'])
            self.assertEqual(scan['dirty'], 1)
            self.assertEqual(list(scan['items']), ['nested/object'])
            (root / 'alias').symlink_to(root / 'nested', target_is_directory=True)
            scan = audit.inspect_tree(root, metadata=True)
            self.assertFalse(scan['complete'])
            self.assertEqual(scan['dirty'], 1)
