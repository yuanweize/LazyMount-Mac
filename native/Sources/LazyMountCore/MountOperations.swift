import Foundation

/// A backend must compare the exact supplied evidence at its own OS boundary.
/// Backend exit is delivered only after its worker has definitively stopped.
public enum MutationProgress: Sendable {
    case verifiedWrite(Observation)
    case timedOut
    case exited(Result<Void, any Error>)
}

public protocol MountOperationBackend: Sendable {
    func observe(_ id: MountID) async throws -> Observation
    func execute(_ lease: OperationLease, expected: Observation) -> AsyncStream<MutationProgress>
}

public struct MountOperations: Sendable {
    public let coordinator: MountCoordinator
    public let backend: any MountOperationBackend

    public init(coordinator: MountCoordinator, backend: any MountOperationBackend) {
        self.coordinator = coordinator
        self.backend = backend
    }

    /// Keep a lease through timeout, cancellation and OS exit. If final
    /// observations cannot be gathered, retaining the lease prevents retry.
    public func perform(_ mutation: Mutation, on id: MountID, operationID: UUID = UUID()) async throws -> MountSnapshot {
        for member in try await coordinator.relatedMounts(for: id) {
            let ticket = try await coordinator.beginObservation(member)
            _ = try await coordinator.observe(ticket, backend.observe(member))
        }
        let lease = try await coordinator.reserve(id, mutation, operationID: operationID)
        return try await Task.detached {
            try await run(lease)
        }.value
    }

    private func run(_ lease: OperationLease) async throws -> MountSnapshot {
        let expected: Observation
        do {
            expected = try await coordinator.operationEvidence(lease)
        } catch {
            await coordinator.releaseUnstarted(lease)
            if error as? SafetyError == .observationChanged { throw SafetyError.staleObservation(lease.mount) }
            throw error
        }
        var completion: Result<Void, any Error>?
        var timedOut = false
        var receipt: Observation?
        for await progress in backend.execute(lease, expected: expected) {
            switch progress {
            case .verifiedWrite(let evidence): receipt = evidence
            case .timedOut:
                timedOut = true
                try await coordinator.markTimedOut(lease)
            case .exited(let result):
                completion = result
            }
        }
        guard let completion else { throw SafetyError.workerExitUnconfirmed }
        // An event may invalidate one verification; request a fresh ticket.
        for _ in 0..<3 {
            let ticket = try await coordinator.beginVerification(lease)
            var current: Observation
            do { current = try await backend.observe(lease.mount) }
            catch { throw SafetyError.verificationUnconfirmed }
            if !timedOut, case .success = completion, let receipt,
               receipt.writeProbe == .passed, receipt.failure == .none,
               current.presence == .mounted, current.probe == .passed, current.failure == .none,
               current.filesystemID != nil, current.filesystemID == receipt.filesystemID,
               current.uuid != nil, current.uuid == receipt.uuid, current.source == receipt.source,
               current.verifiedImageIdentity == receipt.verifiedImageIdentity,
               current.backendVersion == receipt.backendVersion {
                current.writeProbe = .passed
            }
            do {
                let snapshot = try await coordinator.finish(lease, ticket: ticket, verified: current)
                if timedOut { throw SafetyError.operationTimedOut }
                try completion.get()
                let expectedPresence: Presence = lease.mutation == .normalUnmount ? .absent : .mounted
                guard current.presence == expectedPresence,
                      snapshot.health != .blocked, snapshot.health != .unknown else {
                    throw SafetyError.unverifiedIdentity(lease.mount)
                }
                return snapshot
            } catch SafetyError.observationChanged {
                continue
            }
        }
        throw SafetyError.observationChanged
    }
}
