import Foundation
import XCTest
import LazyMountIPC
@testable import LazyMountCore
@testable import LazyMountMenu

/// The interface must never enable an operation the runtime coordinator would refuse.
@MainActor
final class SafetyGateTests: XCTestCase {
    let nas = MountID("nas"), image = MountID("image")
    let uuid = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!

    func testSettingsUsePrimarySidebarDestinationsInsteadOfAnOverflowingSegment() {
        XCTAssertEqual(ManagerPage.primarySettings, [.general, .recovery, .security, .about])
        for page in ManagerPage.primarySettings + [.diagnostics, .updates] {
            XCTAssertTrue(page.tabs.isEmpty)
            XCTAssertEqual(page.navigationTitle, page.title)
        }
        XCTAssertNotEqual(ManagerPage.recovery.navigationTitle, ManagerPage.general.navigationTitle)
        XCTAssertEqual(ManagerPage.storage.tabs, [.storage, .diskImages, .topology])
    }

    func testStopRequiresKnownCleanRcloneQueue() {
        let spec = MountSpec(id: nas, backend: .rclone, mountPoint: "/Volumes/test")
        func allowed(_ queue: TransferSnapshot?) -> Bool {
            let observation = Observation(presence: .mounted, dirtyWrites: .idle, transfers: queue)
            let snapshot = MountSnapshot(id: nas, health: .healthy, observation: observation,
                                         revision: 1, observedAt: Date(), reason: "test")
            let row = VolumeRow(spec: spec, name: "test", enabled: true, engine: "test",
                                snapshot: snapshot, operationID: nil, mutation: nil)
            let status = RuntimeStatus(mode: .active, mounts: [snapshot], activeOperations: [],
                                       automaticMounting: true, activity: [], generation: 1)
            return RuntimeControls.safeToStop(status, rows: [row])
        }
        XCTAssertFalse(allowed(nil))
        XCTAssertFalse(allowed(.init(queued: 1, uploads: 0, errors: 0, cacheBytes: 16, cacheFull: false)))
        XCTAssertFalse(allowed(.init(queued: 0, uploads: 0, errors: 1, cacheBytes: 16, cacheFull: false)))
        XCTAssertTrue(allowed(.init(queued: 0, uploads: 0, errors: 0, cacheBytes: 16, cacheFull: false)))
    }

    func testReleaseOrdering() {
        XCTAssertTrue(Releases.newer("v4.10.0", than: "4.9.9"))
        for tag in ["4.2.0", "v4.0.0", "v4.1.0", "v4.01.1", "v4.2.0-rc", "v5.0.0/other"] {
            XCTAssertFalse(Releases.newer(tag, than: "4.1.0"))
        }
    }

    func testOlderRuntimeCredentialFailureExplainsAbsenceWithoutEnablingRetry() {
        let failure = RuntimeActivity(mount: nas, message: "authenticationUnavailable")
        let status = RuntimeStatus(mode: .active, mounts: [], activeOperations: [],
                                   automaticMounting: true, activity: [failure], generation: 1)
        let spec = MountSpec(id: nas, backend: .smb, mountPoint: "/Volumes/test", expectedSource: "//example/test")
        let absent = MountSnapshot(id: nas, health: .offline, observation: Observation(presence: .absent),
                                   revision: 1, observedAt: Date(), reason: "mount absent")
        let row = VolumeRow(spec: spec, name: "test", enabled: true, engine: "test",
                            snapshot: absent, operationID: nil, mutation: nil, recovery: status.details(for: nas))
        XCTAssertEqual(row.status, "Waiting for credentials")
        XCTAssertEqual(row.symbol, "lock.fill")
        XCTAssertFalse(row.permits(.mount))
        var online = rows(nas: smb(), image: apfs())[0]
        online.recovery = row.recovery
        XCTAssertFalse(online.waitingForCredential)
    }

    private func rows(nas nasObservation: Observation, image imageObservation: Observation,
                      age: TimeInterval = 1) -> [VolumeRow] {
        let specs = [
            MountSpec(id: nas, backend: .smb, mountPoint: "/Volumes/test-nas", expectedSource: "//example/test"),
            MountSpec(id: image, backend: .apfsImage, mountPoint: "/Volumes/test-image",
                      expectedSource: "test-image-identity", expectedUUID: uuid, dependencies: [nas])
        ]
        let observations = [nasObservation, imageObservation]
        return MenuModel.withPermissions(zip(specs, observations).map { spec, observation in
            let snapshot = MountSnapshot(id: spec.id, health: observation.probe == .passed ? .healthy : .unknown,
                                         observation: observation, revision: 1,
                                         observedAt: Date().addingTimeInterval(-age), reason: "test")
            return VolumeRow(spec: spec, name: spec.id.rawValue, enabled: true, engine: "test",
                             snapshot: snapshot, operationID: nil, mutation: nil)
        })
    }
    private func smb(handles: Activity = .idle) -> Observation {
        Observation(presence: .mounted, filesystem: "smbfs", source: "//example/test", probe: .passed,
                    handles: handles, dirtyWrites: .idle, filesystemID: FilesystemID(1, 2))
    }
    private func apfs(handles: Activity = .idle, writes: Activity = .idle) -> Observation {
        Observation(presence: .mounted, filesystem: "apfs", source: "/dev/disk99s1", uuid: uuid,
                    verifiedImageIdentity: "test-image-identity", probe: .passed, handles: handles,
                    dirtyWrites: writes, filesystemID: FilesystemID(3, 4))
    }
    private let absent = Observation(presence: .absent, handles: .idle, dirtyWrites: .idle)

    func testUnresolvedJournalOverridesMutationAndOldHealthySnapshot() throws {
        let existing = rows(nas: smb(), image: apfs(), age: 120)[1]
        let previous = try XCTUnwrap(existing.snapshot)
        let row = VolumeRow(spec: existing.spec, name: "test", enabled: true, engine: "test",
                            snapshot: previous.requiringRecovery(), operationID: UUID(), mutation: .normalUnmount)
        XCTAssertEqual(row.health, .blocked)
        XCTAssertEqual(row.status, "Recovery required")
        XCTAssertNil(row.finderURL)
        XCTAssertFalse(row.permits(.normalRemount))
        XCTAssertEqual(row.snapshot?.observedAt, previous.observedAt)
    }

    func testLegacyReadCannotOpenWritableImage() {
        let imageRow = rows(nas: smb(), image: apfs())[1]
        XCTAssertEqual(imageRow.health, .degraded)
        XCTAssertNil(imageRow.finderURL)
    }

    func testDependentVolumeHoldsItsBackingStorage() {
        let r = rows(nas: smb(), image: apfs())
        XCTAssertFalse(r[0].permits(.normalUnmount))
        XCTAssertFalse(r[0].permits(.normalRemount))
        XCTAssertTrue(r[1].permits(.normalUnmount))
        XCTAssertTrue(r[1].permits(.normalRemount))
        XCTAssertFalse(r[1].permits(.mount))
    }

    func testUnknownOpenFilesOrWritesBlockDetachLikeTheRuntime() {
        // Before the shared gate the interface treated unknown handles as safe.
        XCTAssertFalse(rows(nas: smb(), image: apfs(handles: .unknown))[1].permits(.normalUnmount))
        XCTAssertFalse(rows(nas: smb(), image: apfs(writes: .active))[1].permits(.normalUnmount))
        XCTAssertFalse(rows(nas: smb(), image: apfs(writes: .unknown))[1].permits(.normalRemount))
    }

    func testMountRequiresHealthyBackingStorage() {
        XCTAssertTrue(rows(nas: smb(), image: absent)[1].permits(.mount))
        XCTAssertFalse(rows(nas: absent, image: absent)[1].permits(.mount))
        XCTAssertTrue(rows(nas: absent, image: absent)[0].permits(.mount))
        XCTAssertTrue(rows(nas: smb(), image: absent)[0].permits(.normalUnmount))
    }

    func testStaleEvidenceFailsClosed() {
        let r = rows(nas: smb(), image: absent, age: 600)
        XCTAssertTrue(r.allSatisfy { $0.permitted.isEmpty })
    }

    func testInFlightOperationDisablesControls() {
        var row = rows(nas: smb(), image: absent)[0]
        row = VolumeRow(spec: row.spec, name: row.name, enabled: true, engine: row.engine, snapshot: row.snapshot,
                        operationID: UUID(), mutation: .normalUnmount)
        row.permitted = [.normalUnmount]
        XCTAssertFalse(row.permits(.normalUnmount))
        XCTAssertTrue(QuickVolume(row).permitted.isEmpty)
    }

    func testPendingChildBlocksParentEvenWhenChildStillAppearsAbsent() {
        var candidates = rows(nas: smb(), image: absent)
        let child = candidates[1]
        candidates[1] = VolumeRow(spec: child.spec, name: child.name, enabled: true, engine: child.engine,
                                  snapshot: child.snapshot, operationID: UUID(), mutation: .mount)
        let guarded = MenuModel.withPermissions(candidates)
        XCTAssertTrue(guarded.allSatisfy { $0.permitted.isEmpty })
        XCTAssertFalse(QuickVolume(guarded[0]).permits(.normalUnmount))
        XCTAssertTrue(rows(nas: smb(), image: absent)[0].permits(.normalUnmount))
    }

    func testInvalidTopologyClearsPreviouslyGrantedPermissions() {
        let child = rows(nas: smb(), image: apfs())[1]
        XCTAssertTrue(child.permits(.normalUnmount))
        XCTAssertTrue(MenuModel.withPermissions([child])[0].permitted.isEmpty)
    }
}
