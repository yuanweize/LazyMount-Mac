import Foundation
import XCTest
@testable import LazyMountCore

@MainActor
final class RecoveryScheduleTests: XCTestCase {
    func testTransportUsesBackoffThenCircuitCooldown() {
        let start = Date(timeIntervalSinceReferenceDate: 1)
        var policy = RecoverySchedule()
        for seconds in [5, 10, 20, 40, 300] {
            policy.recordFailure(.transport, now: start, cooldown: 300, jitter: 0)
            XCTAssertFalse(policy.permitsAttempt(at: start.addingTimeInterval(Double(seconds) - 0.1)))
            XCTAssertTrue(policy.permitsAttempt(at: start.addingTimeInterval(Double(seconds))))
        }
    }

    func testBusyIdentityCorruptionAndUnknownNeedManualAction() {
        for failure in [FailureKind.busy, .identityMismatch, .corruption, .unknown, .timeout] {
            let now = Date()
            var policy = RecoverySchedule()
            policy.recordFailure(failure, now: now, cooldown: 30, jitter: 0.1)
            XCTAssertFalse(policy.permitsAttempt(at: now.addingTimeInterval(3600)))
            policy.reset()
            XCTAssertTrue(policy.permitsAttempt(at: now))
        }
    }

    func testTopologySortsParentBeforeChildAndScopesIndependentBranches() throws {
        let a = MountID("a"), b = MountID("b"), c = MountID("c")
        let topology = try Topology([
            MountSpec(id: a, backend: .smb, mountPoint: "/Volumes/A", expectedSource: "//example/a", dependencies: [b]),
            MountSpec(id: b, backend: .smb, mountPoint: "/Volumes/B", expectedSource: "//example/b"),
            MountSpec(id: c, backend: .smb, mountPoint: "/Volumes/C", expectedSource: "//example/c")
        ])
        XCTAssertEqual(topology.mountOrder, [b, c, a])
        XCTAssertTrue(topology.operationScope(for: c).isDisjoint(with: topology.operationScope(for: a)))
        XCTAssertFalse(topology.operationScope(for: a).isDisjoint(with: topology.operationScope(for: b)))
    }

    func testNewerObservationAndOperationFinalizationFenceOutSlowRead() async throws {
        let id = MountID("volume")
        let spec = MountSpec(id: id, backend: .smb, mountPoint: "/Volumes/Volume", expectedSource: "//example/volume")
        let coordinator = MountCoordinator(topology: try Topology([spec]))
        let old = try await coordinator.beginObservation(id)
        let newer = try await coordinator.beginObservation(id)
        _ = try await coordinator.observe(newer, Observation(presence: .absent, handles: .idle, dirtyWrites: .idle))
        do {
            _ = try await coordinator.observe(old, Observation(presence: .unreadable))
            XCTFail("Stale observation was accepted")
        } catch { XCTAssertEqual(error as? SafetyError, .observationChanged) }
        let lease = try await coordinator.reserve(id, .mount)
        let inFlight = try await coordinator.beginObservation(id)
        let verification = try await coordinator.beginVerification(lease)
        _ = try await coordinator.finish(lease, ticket: verification, verified: Observation(presence: .unknown))
        do {
            _ = try await coordinator.observe(inFlight, Observation(presence: .absent))
            XCTFail("Pre-completion probe overwrote operation evidence")
        } catch { XCTAssertEqual(error as? SafetyError, .observationChanged) }
    }
}
