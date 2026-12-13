import Foundation
import LazyMountCore
import XCTest
@testable import LazyMountMac

final class MigrationImportJournalTests: XCTestCase {
    func testInterruptedFirstImportIsUnchangedAndCanBeRetried() throws {
        try withDirectory { directory in
            let store = NativeConfigurationStore(directory: directory)
            let journal = MigrationImportJournal(directory: directory)
            XCTAssertNil(try journal.reconcile())
            let prepared = try store.prepare(configuration("archive"))
            let previous = NativeConfigurationStore.emptyRevision
            let operation = try journal.prepare(proposed: prepared, expectedRevision: previous, installations: [])
            let reopened = MigrationImportJournal(directory: directory)
            XCTAssertEqual(try reopened.reconcile()?.outcome, .unchanged)
            XCTAssertEqual(try reopened.prepare(proposed: prepared, expectedRevision: previous, installations: []), operation)
            let other = try store.prepare(configuration("another"))
            XCTAssertThrowsError(try reopened.prepare(proposed: other, expectedRevision: previous, installations: [])) {
                XCTAssertEqual($0 as? MigrationImportError, .unresolvedImport)
            }
            _ = try store.commit(prepared, expectedRevision: previous)
            XCTAssertEqual(try reopened.reconcile()?.outcome, .imported)
            XCTAssertNil(try reopened.rollbackConfiguration(for: operation.id))
        }
    }

    func testRecoverCommittedImportAndPrivateBackupAfterRestart() throws {
        try withDirectory { directory in
            let store = NativeConfigurationStore(directory: directory)
            let original = try store.commit(configuration("present"), expectedRevision: NativeConfigurationStore.emptyRevision)
            let journal = MigrationImportJournal(directory: directory)
            let newConfiguration = try original.configuration.replacing(mount: smb("archive"), profile: profile("archive"))
            let prepared = try store.prepare(newConfiguration)
            let operation = try journal.prepare(proposed: prepared, expectedRevision: original.revision, installations: [])
            _ = try store.commit(prepared, expectedRevision: original.revision)
            let reopened = MigrationImportJournal(directory: directory)
            let recovery = try XCTUnwrap(reopened.reconcile())
            XCTAssertEqual(recovery.record.id, operation.id)
            XCTAssertEqual(recovery.outcome, .imported)
            let recovered = try XCTUnwrap(reopened.rollbackConfiguration(for: operation.id))
            XCTAssertEqual(try recovered.encoded(), try original.configuration.encoded())
            let folder = directory.appendingPathComponent("migration-import", isDirectory: true)
            XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: folder.path)[.posixPermissions] as? Int, 0o700)
            for name in try FileManager.default.contentsOfDirectory(atPath: folder.path) {
                let path = folder.appendingPathComponent(name).path
                XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int, 0o600)
            }
        }
    }

    func testConcurrentConfigurationChangeConflictsAndDoesNotReplay() throws {
        try withDirectory { directory in
            let store = NativeConfigurationStore(directory: directory)
            let original = try store.commit(configuration("present"), expectedRevision: NativeConfigurationStore.emptyRevision)
            let journal = MigrationImportJournal(directory: directory)
            let prepared = try store.prepare(configuration("archive"))
            let operation = try journal.prepare(proposed: prepared, expectedRevision: original.revision, installations: [])
            let concurrent = try store.commit(configuration("concurrent"), expectedRevision: original.revision)
            XCTAssertThrowsError(try store.commit(prepared, expectedRevision: original.revision)) {
                XCTAssertEqual($0 as? SettingsError, .revisionConflict)
            }
            XCTAssertEqual(try journal.reconcile()?.outcome, .conflict)
            XCTAssertThrowsError(try journal.markApplied(operation.id)) {
                XCTAssertEqual($0 as? MigrationImportError, .unresolvedImport)
            }
            XCTAssertNil(try journal.reconcile()?.record.appliedAt)
            XCTAssertThrowsError(try journal.rollbackConfiguration(for: operation.id)) {
                XCTAssertEqual($0 as? MigrationImportError, .unresolvedImport)
            }
            XCTAssertEqual(try store.load().revision, concurrent.revision)
        }
    }

    func testAcknowledgedImportDoesNotBlockLaterImportsAfterSettingsEdit() throws {
        try withDirectory { directory in
            let store = NativeConfigurationStore(directory: directory)
            let journal = MigrationImportJournal(directory: directory)
            let first = try store.prepare(configuration("archive"))
            let initial = try journal.prepare(proposed: first, expectedRevision: NativeConfigurationStore.emptyRevision,
                                              installations: [])
            _ = try store.commit(first, expectedRevision: initial.originalRevision)
            let applied = try journal.markApplied(initial.id)
            XCTAssertNotNil(applied.appliedAt)
            XCTAssertEqual(try journal.markApplied(initial.id), applied)

            let ordinary = try store.commit(configuration("present"), expectedRevision: first.snapshot.revision)
            XCTAssertEqual(try journal.reconcile()?.outcome, .conflict)
            XCTAssertThrowsError(try journal.rollbackConfiguration(for: initial.id))
            let second = try store.prepare(configuration("photos"))
            let next = try journal.prepare(proposed: second, expectedRevision: ordinary.revision, installations: [])
            XCTAssertNotEqual(next.id, initial.id)
            XCTAssertNil(next.appliedAt)
            XCTAssertEqual(try journal.reconcile()?.outcome, .unchanged)
            _ = try store.commit(second, expectedRevision: ordinary.revision)
            _ = try journal.markApplied(next.id)
            let backup = try XCTUnwrap(journal.rollbackConfiguration(for: next.id))
            XCTAssertEqual(try backup.encoded(), try ordinary.configuration.encoded())
        }
    }

    func testInvalidOwnershipManifestAndCorruptBackupFailClosed() throws {
        try withDirectory { directory in
            let store = NativeConfigurationStore(directory: directory)
            let original = try store.commit(configuration("present"), expectedRevision: NativeConfigurationStore.emptyRevision)
            let journal = MigrationImportJournal(directory: directory)
            let prepared = try store.prepare(configuration("archive"))
            let fake = LegacyInstallation(generation: 2, launchAgentLabels: ["unrelated.service"], files: [])
            XCTAssertThrowsError(try journal.prepare(proposed: prepared, expectedRevision: original.revision,
                                                     installations: [fake])) {
                XCTAssertEqual($0 as? MigrationImportError, .invalidManifest)
            }
            XCTAssertNil(try journal.reconcile())
            let operation = try journal.prepare(proposed: prepared, expectedRevision: original.revision, installations: [])
            let backup = directory.appendingPathComponent("migration-import/original-\(operation.id.uuidString).json")
            try Data("tampered".utf8).write(to: backup)
            XCTAssertThrowsError(try journal.reconcile()) {
                XCTAssertEqual($0 as? MigrationImportError, .invalidRecord)
            }
        }
    }

    private func configuration(_ name: String) throws -> NativeConfiguration {
        try NativeConfiguration(mounts: [], profiles: [:])
            .replacing(mount: smb(name), profile: profile(name))
    }

    private func smb(_ name: String) -> MountSpec {
        MountSpec(id: MountID(name), backend: .smb, mountPoint: "/Volumes/\(name)",
                  expectedSource: "//reader@offline.example.test/\(name)")
    }

    private func profile(_ name: String) -> StorageProfile {
        StorageProfile(displayName: name, enabled: false, autoMount: false, engine: .netFS, provider: .smb,
                       smb: SMBProfile(host: "offline.example.test", share: name, account: "reader"))
    }

    private func withDirectory(_ body: (URL) throws -> Void) throws {
        let directory = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("lazymount-import-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try body(directory)
    }
}
