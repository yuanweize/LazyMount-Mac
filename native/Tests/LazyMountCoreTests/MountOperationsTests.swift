import XCTest
@testable import LazyMountCore

@MainActor
final class MountOperationsTests: XCTestCase {
    private final class Backend: MountOperationBackend {
        let mutation = AsyncStream<MutationProgress>.makeStream()
        let started = AsyncStream<Void>.makeStream()

        func observe(_ id: MountID) async throws -> Observation {
            Observation(presence: .absent, handles: .idle, dirtyWrites: .idle)
        }

        func execute(_ lease: OperationLease, expected: Observation) -> AsyncStream<MutationProgress> {
            started.continuation.yield()
            started.continuation.finish()
            return mutation.stream
        }
    }

    func testTimeoutRetainsReservationThroughCancellationAndWorkerExit() async throws {
        let id = MountID("fixture")
        let coordinator = MountCoordinator(topology: try Topology([
            MountSpec(id: id, backend: .smb, mountPoint: "/Volumes/fixture", expectedSource: "//example/fixture")
        ]))
        let backend = Backend()
        let operations = MountOperations(coordinator: coordinator, backend: backend)
        let task = Task { try await operations.perform(.mount, on: id) }
        for await _ in backend.started.stream {}
        task.cancel()
        backend.mutation.continuation.yield(.timedOut)
        var snapshot: MountSnapshot?
        for _ in 0..<20 {
            snapshot = await coordinator.snapshots().first
            if snapshot?.health == .blocked { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(snapshot?.health, .blocked)
        do {
            _ = try await coordinator.reserve(id, .mount)
            XCTFail("Reservation must remain held")
        } catch { XCTAssertEqual(error as? SafetyError, .operationInProgress(id)) }
        backend.mutation.continuation.yield(.exited(.success(())))
        backend.mutation.continuation.finish()
        do {
            _ = try await task.value
            XCTFail("Timed-out operation cannot report success")
        } catch { XCTAssertEqual(error as? SafetyError, .operationTimedOut) }
        _ = try await coordinator.reserve(id, .mount)
    }
}
