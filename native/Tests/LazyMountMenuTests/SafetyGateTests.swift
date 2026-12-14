import Foundation
import XCTest
@testable import LazyMountCore
@testable import LazyMountMenu

/// The interface must never enable an operation the runtime coordinator would refuse.
@MainActor
final class SafetyGateTests: XCTestCase {
    let nas = MountID("nas"), image = MountID("image")
    let uuid = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!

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
