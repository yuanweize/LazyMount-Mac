import XCTest
@testable import LazyMountCore

@MainActor
final class CoordinatorTests: XCTestCase {
    let smb = MountID("nas"), apfs = MountID("image"), cloud = MountID("cloud")
    let uuid = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!
    func topology() throws -> Topology {
        try Topology([
            MountSpec(id: smb, backend: .smb, mountPoint: "/Volumes/test-nas", expectedSource: "//example/test"),
            MountSpec(id: apfs, backend: .apfsImage, mountPoint: "/Volumes/test-image", expectedSource: "test-image-identity",
                      expectedUUID: uuid, dependencies: [smb]),
            MountSpec(id: cloud, backend: .rclone, mountPoint: "/Volumes/test-cloud", expectedSource: "test-remote")
        ])
    }
    func goodSMB(handles: Activity = .idle, writes: Activity = .idle) -> Observation {
        Observation(presence: .mounted, filesystem: "smbfs", source: "//example/test", probe: .passed,
                    handles: handles, dirtyWrites: writes, filesystemID: FilesystemID(1, 2))
    }
    func goodAPFS(uuid value: UUID? = nil) -> Observation {
        Observation(presence: .mounted, filesystem: "apfs", source: "/dev/disk99s1", uuid: value ?? uuid,
                    verifiedImageIdentity: "test-image-identity", probe: .passed, handles: .idle,
                    dirtyWrites: .idle, filesystemID: FilesystemID(3, 4), writeProbe: .passed)
    }
    let absent = Observation(presence: .absent, handles: .idle, dirtyWrites: .idle)
    func expect(_ expected: SafetyError, _ operation: () async throws -> Void,
                file: StaticString = #filePath, line: UInt = #line) async {
        do { try await operation(); XCTFail("Expected \(expected)", file: file, line: line) }
        catch { XCTAssertEqual(error as? SafetyError, expected, file: file, line: line) }
    }
    func testReadableRcloneWithUnknownQueueIsDegraded() async throws {
        let coordinator = MountCoordinator(topology: try topology())
        let state = try await coordinator.observe(cloud, Observation(presence: .mounted, filesystem: "nfs",
            source: "test-remote", probe: .passed, dirtyWrites: .unknown))
        XCTAssertEqual(state.health, .degraded)
    }

    func testRecoveryBindingAndRetryLimit() throws {
        var image = try XCTUnwrap(topology().mounts[apfs])
        image.recovery = .init(binding: image, forceDetach: true, repair: true)
        XCTAssertTrue(image.authorizedRecovery?.forceDetach == true)
        for (path, pin, readOnly) in [("other", uuid, false), ("test-image-identity", UUID(), false),
                                      ("test-image-identity", uuid, true)] {
            var other = MountSpec(id: apfs, backend: .apfsImage, mountPoint: image.mountPoint,
                                  expectedSource: path, expectedUUID: pin, readOnly: readOnly)
            other.recovery = image.recovery
            XCTAssertNil(other.authorizedRecovery)
        }
        var schedule = RecoverySchedule()
        let now = Date()
        for _ in 0..<3 { schedule.recordRecoveryFailure(now: now, transient: false) }
        XCTAssertFalse(schedule.permitsAttempt(at: .distantFuture))
        schedule.reset()
        for _ in 0..<10 { schedule.recordRecoveryFailure(now: now, transient: true) }
        XCTAssertFalse(schedule.permitsAttempt(at: now))
        XCTAssertTrue(schedule.permitsAttempt(at: now.addingTimeInterval(400)))
    }

    func testTopologyRejectsCycleAndUnpinnedIdentity() throws {
        XCTAssertThrowsError(try Topology([
            MountSpec(id: smb, backend: .smb, mountPoint: "/a", expectedSource: "s", dependencies: [apfs]),
            MountSpec(id: apfs, backend: .apfsImage, mountPoint: "/b", expectedSource: "i",
                      expectedUUID: uuid, dependencies: [smb])
        ]))
        XCTAssertThrowsError(try Topology([MountSpec(id: apfs, backend: .apfsImage, mountPoint: "/image", expectedSource: "i")]))
        XCTAssertThrowsError(try Topology([MountSpec(id: smb, backend: .smb, mountPoint: "/a/../b", expectedSource: "s")]))
    }
    func testReadHealthRecoversIndependentlyOfQueueEvidence() async throws {
        let c = MountCoordinator(topology: try topology())
        for (probe, failure, expected) in [(Probe.unknown, FailureKind.none, Health.unknown),
                                           (.failed, .transport, .degraded), (.failed, .permission, .blocked),
                                           (.unknown, .timeout, .blocked), (.passed, .none, .healthy)] {
            let item = Observation(presence: .mounted, filesystem: "smbfs", source: "//example/test",
                                   probe: probe, failure: failure, filesystemID: FilesystemID(1, 2))
            let result = try await c.observe(smb, item)
            XCTAssertEqual(result.health, expected)
        }
        await expect(.busyOrUnknown(smb)) { _ = try await c.reserve(smb, .normalUnmount) }
    }
    func testWrongFilesystemAndUUIDFailClosed() async throws {
        let c = MountCoordinator(topology: try topology())
        let wrong = try await c.observe(smb, Observation(presence: .mounted, filesystem: "apfs",
                                         source: "//example/test", probe: .passed))
        XCTAssertEqual(wrong.health, .blocked)
        let image = try await c.observe(apfs, goodAPFS(uuid: UUID()))
        XCTAssertEqual(image.health, .blocked)
    }
    func testUnreadableAndOccupiedNeverMount() async throws {
        let c = MountCoordinator(topology: try topology())
        for presence in [Presence.unreadable, .occupied, .unknown] {
            _ = try await c.observe(cloud, Observation(presence: presence))
            await expect(.unsafePresence(cloud)) { _ = try await c.reserve(self.cloud, .mount) }
        }
    }
    func testMissingBackingCanReturnUnderPinnedImageOnly() async throws {
        let path = "/Volumes/test-nas/test.sparsebundle"
        let parent = try XCTUnwrap(topology().mounts[smb])
        let image = MountSpec(id: apfs, backend: .apfsImage, mountPoint: "/Volumes/image",
                              expectedSource: path, expectedUUID: uuid, dependencies: [smb])
        let c = MountCoordinator(topology: try Topology([parent, image]))
        _ = try await c.observe(smb, absent)
        func residual(_ pin: UUID) -> Observation {
            Observation(presence: .mounted, filesystem: "apfs", uuid: pin, verifiedImageIdentity: path,
                        handles: .idle, dirtyWrites: .idle, failure: .staleHandle,
                        filesystemID: FilesystemID(3, 4), backendVersion: "DiskImages2")
        }
        _ = try await c.observe(apfs, residual(UUID()))
        await expect(.dependentNotAbsent(apfs)) { _ = try await c.reserve(self.smb, .mount) }
        _ = try await c.observe(apfs, residual(uuid))
        _ = try await c.reserve(smb, .mount)
    }

    func testParentUnmountBlockedByMountedImage() async throws {
        let c = MountCoordinator(topology: try topology())
        _ = try await c.observe(smb, goodSMB())
        _ = try await c.observe(apfs, goodAPFS())
        await expect(.dependentNotAbsent(apfs)) { _ = try await c.reserve(self.smb, .normalUnmount) }
    }
    func testDirtyAndUnknownActivityBlockUnmount() async throws {
        let c = MountCoordinator(topology: try topology())
        _ = try await c.observe(apfs, absent)
        for activity in [Activity.active, .unknown] {
            _ = try await c.observe(smb, goodSMB(writes: activity))
            await expect(.busyOrUnknown(smb)) { _ = try await c.reserve(self.smb, .normalUnmount) }
        }
    }
    func testMountRequiresHealthyBacking() async throws {
        let c = MountCoordinator(topology: try topology())
        _ = try await c.observe(smb, absent)
        _ = try await c.observe(apfs, absent)
        await expect(.dependencyNotHealthy(smb)) { _ = try await c.reserve(self.apfs, .mount) }
    }
    func testLeaseInvalidatedByObservationAndRetainedUntilFinish() async throws {
        let c = MountCoordinator(topology: try topology())
        _ = try await c.observe(smb, goodSMB())
        _ = try await c.observe(apfs, absent)
        let lease = try await c.reserve(apfs, .mount)
        try await c.revalidate(lease)
        _ = try await c.observe(smb, absent)
        await expect(.observationChanged) { try await c.revalidate(lease) }
        await expect(.operationInProgress(apfs)) { _ = try await c.reserve(self.smb, .mount) }
        let ticket = try await c.beginVerification(lease)
        try await c.finish(lease, ticket: ticket, verified: absent)
        await expect(.invalidLease) { try await c.revalidate(lease) }
    }
    func testIndependentMountsMayReserveConcurrently() async throws {
        let c = MountCoordinator(topology: try topology())
        _ = try await c.observe(smb, goodSMB())
        _ = try await c.observe(apfs, absent)
        _ = try await c.observe(cloud, absent)
        let a = try await c.reserve(apfs, .mount)
        let b = try await c.reserve(cloud, .mount)
        let at = try await c.beginVerification(a)
        try await c.finish(a, ticket: at, verified: goodAPFS())
        let bt = try await c.beginVerification(b)
        try await c.finish(b, ticket: bt, verified: absent)
        let snapshots = await c.snapshots()
        XCTAssertEqual(snapshots.first { $0.id == apfs }?.health, .healthy)
    }
    func testConcurrentStateUpdatesNotLost() async throws {
        let c = MountCoordinator(topology: try topology())
        let smbID = smb, apfsID = apfs
        let smbValue = goodSMB(), apfsValue = goodAPFS()
        async let a = c.observe(smbID, smbValue)
        async let b = c.observe(apfsID, apfsValue)
        _ = try await (a,b)
        let snapshots = await c.snapshots()
        XCTAssertEqual(Set(snapshots.map(\.id)), Set([smb,apfs]))
        XCTAssertNotEqual(snapshots[0].revision, snapshots[1].revision)
    }
    func testExpiredObservationCannotAuthorize() async throws {
        let c = MountCoordinator(topology: try topology(), freshness: .milliseconds(5))
        _ = try await c.observe(cloud, absent)
        try await Task.sleep(for: .milliseconds(30))
        await expect(.staleObservation(cloud)) { _ = try await c.reserve(self.cloud, .mount) }
        let snapshots = await c.snapshots()
        XCTAssertEqual(snapshots.first?.health, .unknown)
    }
    func testAPFSRequiresVerifiedBackingIdentityNotDeviceName() async throws {
        let c = MountCoordinator(topology: try topology())
        let missing = try await c.observe(apfs, Observation(presence: .mounted, filesystem: "apfs",
            source: "test-image-identity", uuid: uuid, probe: .passed))
        XCTAssertEqual(missing.health, .blocked)
        let valid = try await c.observe(apfs, Observation(presence: .mounted, filesystem: "apfs",
            source: "/dev/disk72s1", uuid: uuid, verifiedImageIdentity: "test-image-identity", probe: .passed))
        XCTAssertEqual(valid.health, .degraded)
        let failed = try await c.observe(apfs, Observation(presence: .mounted, filesystem: "apfs",
            uuid: uuid, verifiedImageIdentity: "test-image-identity", probe: .passed,
            failure: .invalidArgument, filesystemID: FilesystemID(3, 4), writeProbe: .failed))
        XCTAssertEqual(failed.health, .blocked)
        XCTAssertEqual(failed.observation.writeBack, .unknown)
        XCTAssertEqual(goodAPFS().writeBack, .unknown)
    }
    func testUnknownDirtyStateCannotMount() async throws {
        let c = MountCoordinator(topology: try topology())
        _ = try await c.observe(cloud, Observation(presence: .absent))
        await expect(.busyOrUnknown(cloud)) { _ = try await c.reserve(self.cloud, .mount) }
    }
    func testDependencyFailureDegradesSnapshot() async throws {
        let c = MountCoordinator(topology: try topology())
        _ = try await c.observe(smb, goodSMB())
        _ = try await c.observe(apfs, goodAPFS())
        _ = try await c.observe(smb, absent)
        let snapshots = await c.snapshots()
        XCTAssertEqual(snapshots.first { $0.id == apfs }?.health, .degraded)
    }
    func testFinalVerificationCannotOverwriteNewEvent() async throws {
        let c = MountCoordinator(topology: try topology())
        _ = try await c.observe(cloud, absent)
        let lease = try await c.reserve(cloud, .mount)
        let ticket = try await c.beginVerification(lease)
        _ = try await c.observe(cloud, Observation(presence: .unknown))
        await expect(.observationChanged) { try await c.finish(lease, ticket: ticket, verified: self.absent) }
        await expect(.operationInProgress(cloud)) { _ = try await c.reserve(self.cloud, .mount) }
        let next = try await c.beginVerification(lease)
        try await c.finish(lease, ticket: next, verified: Observation(presence: .unknown))
        await expect(.invalidLease) { try await c.finish(lease, ticket: next, verified: self.absent) }
    }

}
