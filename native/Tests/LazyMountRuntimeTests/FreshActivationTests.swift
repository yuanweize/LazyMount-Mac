import Foundation
import XCTest
import LazyMountCore
import LazyMountIPC
@testable import LazyMountMac
@testable import LazyMountRuntime

final class FreshActivationTests: XCTestCase {
    func testCredentialFailuresPersistWithoutAutomaticRetries() throws {
        let id = MountID("a")
        for error in ["keychainAuthorizationRequired", "authenticationUnavailable"] {
            var journal = RuntimeJournal()
            journal.recordFailure(error, for: id)
            let saved = try JSONDecoder().decode(RuntimeJournal.self, from: JSONEncoder().encode(journal))
            let schedule = try XCTUnwrap(saved.recovery["a"])
            XCTAssertTrue(RecoveryState(schedule: schedule, suppressed: false, automatic: true).requiresAction)
            XCTAssertNil(schedule.nextRetry)
            XCTAssertFalse(schedule.permitsAttempt(at: .distantFuture))
        }
        var journal = RuntimeJournal()
        journal.recordFailure("transportUnavailable", for: id)
        let schedule = try XCTUnwrap(journal.recovery["a"])
        XCTAssertNotNil(RecoveryState(schedule: schedule, suppressed: false, automatic: true).nextRetry)
        XCTAssertNil(RecoveryState(schedule: schedule, suppressed: true, automatic: true).nextRetry)
        XCTAssertNil(RecoveryState(schedule: schedule, suppressed: false, automatic: false).nextRetry)
    }

    func testRecoveryHistoryAcrossRuntimeVersions() throws {
        let id = MountID("a")
        func details(_ events: [RuntimeActivity]) throws -> RecoveryDetails {
            let status = RuntimeStatus(mode: .active, mounts: [], activeOperations: [], automaticMounting: true,
                                       activity: events, generation: 1)
            return try JSONDecoder().decode(RuntimeStatus.self, from: JSONEncoder().encode(status)).details(for: id)
        }
        let old = RuntimeActivity(mount: id, message: "operationVerified")
        let error = RuntimeActivity(mount: id, message: "authenticationUnavailable")
        let failed = try details([error, old])
        XCTAssertNil(failed.lastConnected)
        XCTAssertNil(failed.state)
        XCTAssertEqual(failed.unresolvedError, error.message)
        let connected = RuntimeActivity(mount: id, message: "operationVerified", mutation: .normalRemount)
        let eject = RuntimeActivity(mount: id, message: "operationVerified", mutation: .normalUnmount)
        let recovered = try details([eject, connected, error, old])
        XCTAssertNil(recovered.unresolvedError)
        XCTAssertEqual(recovered.lastError, error.message)
        XCTAssertEqual(recovered.lastConnected, connected.timestamp)
    }

    func testHandoffRequiresCleanAbsenceOrVerifiedKernelMount() {
        let local = MountSpec(id: MountID("a"), backend: .smb, mountPoint: "/Volumes/test", expectedSource: "//example/test")
        let cloud = MountSpec(id: MountID("b"), backend: .rclone, mountPoint: "/Volumes/cloud", expectedSource: "example")
        let check = StorageRuntime.admissibleForHandoff
        XCTAssertFalse(check(cloud, Observation(presence: .absent)))
        XCTAssertTrue(check(cloud, Observation(presence: .absent, handles: .idle, dirtyWrites: .idle)))
        XCTAssertFalse(check(cloud, Observation(presence: .mounted, filesystem: "nfs", source: "example",
                                                probe: .passed, dirtyWrites: .idle, filesystemID: FilesystemID(1, 2))))
        func kernel(_ source: String, _ probe: Probe) -> Observation {
            Observation(presence: .mounted, filesystem: "smbfs", source: source, probe: probe,
                        dirtyWrites: .idle, filesystemID: FilesystemID(1, 2))
        }
        XCTAssertFalse(check(local, kernel("//other/test", .passed)))
        XCTAssertFalse(check(local, kernel("//example/test", .unknown)))
        XCTAssertTrue(check(local, kernel("//example/test", .passed)))
    }

    private func fixture() throws -> URL {
        let root = URL(fileURLWithPath: "/private/tmp/lazymount-production-fixture-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        return root
    }

    @MainActor
    func testPendingUnmountBlocksStatusEvenBeforeFirstSample() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = MountID("fixture")
        let operation = RuntimeOperation(mount: id, mutation: .normalUnmount, manual: true)
        let file = RuntimeJournalFile(directory: root)
        var journal = try file.load()
        journal.pending.append(operation)
        try file.save(journal)
        let runtime = try StorageRuntime(directory: root, authorityProvider: nil)
        let status = await runtime.request(.status).status
        XCTAssertEqual(status?.activeOperations.first?.id, operation.id)
        XCTAssertEqual(status?.mounts.first?.health, .blocked)
        XCTAssertEqual(status?.mounts.first?.observation.failure, .recoveryRequired)
        XCTAssertEqual(try file.load().pending.first?.id, operation.id)
        await runtime.shutdown()
    }

    func testPreActivationJournalDefaultsToObserve() throws {
        let data = Data(#"{"schema":1,"automatic":true,"suppressed":[],"pending":[],"activity":[]}"#.utf8)
        let journal = try JSONDecoder().decode(RuntimeJournal.self, from: data)
        XCTAssertFalse(journal.freshActivation)
        XCTAssertFalse(journal.migratedActivation)
        XCTAssertNil(journal.activationRevision)
    }

    func testNoLegacyPrerequisiteButRejectsResidualStateAndDanglingLinks() throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try FreshInstallationAuthority.inspectFiles(home: root)
        let old = root.appendingPathComponent("Library/Application Support/LazyMount")
        try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try Data().write(to: old.appendingPathComponent("service.lock"))
        try FreshInstallationAuthority.inspectFiles(home: root)
        let marker = old.appendingPathComponent("status.json")
        try Data().write(to: marker)
        XCTAssertThrowsError(try FreshInstallationAuthority.inspectFiles(home: root))
        try FileManager.default.removeItem(at: marker)
        let scripts = root.appendingPathComponent("Scripts")
        try FileManager.default.createDirectory(at: scripts, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: scripts.appendingPathComponent("mount_manager.sh"),
                                                  withDestinationURL: marker)
        XCTAssertThrowsError(try FreshInstallationAuthority.inspectFiles(home: root))
    }

    #if DEBUG
    @MainActor
    func testActivationRequiresRevisionAndBothLocksThenRestartsPaused() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let provider: StorageRuntime.AuthorityProvider = { try ProductionAuthority(disposableDirectory: root) }
        let empty = NativeConfigurationStore.emptyRevision
        do {
            let runtime = try StorageRuntime(directory: root, authorityProvider: provider)
            await runtime.start(requestedActive: false)
            let wrong = await runtime.request(.activateFreshInstallation(expectedRevision: "other"))
            XCTAssertEqual(wrong.error, "activationUnavailable")
            for name in ["service.lock", "production.lock"] {
                let fd = open(root.appendingPathComponent(name).path, O_RDWR | O_CREAT, 0o600)
                XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
                let busy = await runtime.request(.activateFreshInstallation(expectedRevision: empty))
                close(fd)
                XCTAssertEqual(busy.error, "legacyWriterRequiresHandoff")
                XCTAssertEqual(try NativeConfigurationStore(directory: root).load().revision, empty)
            }
            let activated = await runtime.request(.activateFreshInstallation(expectedRevision: empty))
            XCTAssertNil(activated.error)
            let revision = try XCTUnwrap(activated.revision)
            XCTAssertNotEqual(revision, empty)
            XCTAssertEqual(try RuntimeJournalFile(directory: root).load().activationRevision, revision)
            let status = await runtime.request(.status).status
            XCTAssertEqual(status?.mode, .active)
            XCTAssertEqual(status?.automaticMounting, true)
            let paused = await runtime.request(.setAutomaticMounting(false))
            XCTAssertNil(paused.error)
            XCTAssertThrowsError(try provider())
            let stale = await runtime.request(.activateFreshInstallation(expectedRevision: empty))
            XCTAssertNotNil(stale.error)
            await runtime.shutdown()
        }
        do {
            let restarted = try StorageRuntime(directory: root, authorityProvider: provider)
            await restarted.start(requestedActive: false)
            let status = await restarted.request(.status).status
            XCTAssertEqual(status?.mode, .active)
            XCTAssertEqual(status?.automaticMounting, false)
            await restarted.shutdown()
        }
        var journal = try RuntimeJournalFile(directory: root).load()
        journal.activationRevision = "stale"
        try RuntimeJournalFile(directory: root).save(journal)
        let changed = try StorageRuntime(directory: root, authorityProvider: provider)
        await changed.start(requestedActive: false)
        let status = await changed.request(.status).status
        XCTAssertEqual(status?.mode, .observe)
        await changed.shutdown()
    }
    #endif
}
