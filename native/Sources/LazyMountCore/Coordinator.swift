import Foundation

public enum Mutation: String, Codable, Sendable {
    case mount, normalUnmount, normalRemount
}
public enum SafetyError: Error, Equatable, Sendable {
    case unknownMount, staleObservation(MountID), unverifiedIdentity(MountID), unsafePresence(MountID)
    case dependencyNotHealthy(MountID), dependentNotAbsent(MountID)
    case busyOrUnknown(MountID), unsafeFailure(MountID), operationInProgress(MountID)
    case invalidLease, observationChanged, operationTimedOut, workerExitUnconfirmed, verificationUnconfirmed
}
public struct OperationLease: Sendable, Equatable {
    public let id: UUID
    public let mount: MountID
    public let mutation: Mutation
    fileprivate let revisions: [MountID: UInt64]
    fileprivate let related: Set<MountID>
}

public struct VerificationTicket: Sendable, Equatable {
    fileprivate let leaseID: UUID
    fileprivate let revisions: [MountID: UInt64]
    fileprivate let nonce: UUID
}
public struct ObservationTicket: Sendable {
    fileprivate let mount: MountID
    fileprivate let generation: UInt64
}

// Single writer. A lease is a reservation, not authority to execute a real system
// operation. A future executor must re-observe and revalidate at the OS boundary.
public actor MountCoordinator {
    private struct Record: Sendable {
        let snapshot: MountSnapshot
        let monotonic: ContinuousClock.Instant
    }
    private let topology: Topology
    private let freshness: Duration
    private let clock = ContinuousClock()
    private var records: [MountID: Record] = [:]
    private var operations: [UUID: OperationLease] = [:]
    private var verifications: [UUID: VerificationTicket] = [:]
    private var timedOut = Set<UUID>()
    private var revision: UInt64 = 0
    private var samples = [MountID: UInt64]()

    public init(topology: Topology, freshness: Duration = .seconds(30)) {
        precondition(freshness > .zero)
        self.topology = topology; self.freshness = freshness
    }
    public static func identityMatches(_ spec: MountSpec, _ observation: Observation) -> Bool {
        guard observation.presence == .mounted, let fs = observation.filesystem,
              spec.allowedFileSystems.contains(fs) else { return false }
        if spec.backend == .apfsImage {
            guard observation.verifiedImageIdentity == spec.expectedSource else { return false }
        } else {
            guard observation.source == spec.expectedSource else { return false }
        }
        if let uuid = spec.expectedUUID { return observation.uuid == uuid }
        return true
    }
    private func classify(_ spec: MountSpec, _ observation: Observation) -> (Health, String) {
        if observation.failure == .timeout { return (.blocked, "probe deadline exceeded") }
        if observation.failure == .permission { return (.blocked, "access denied") }
        switch observation.presence {
        case .absent: return (.offline, "mount absent")
        case .occupied, .unreadable: return (.blocked, "mount point unsafe")
        case .unknown:
            if observation.failure == .identityMismatch { return (.blocked, "identity is ambiguous") }
            return (.unknown, "presence unknown")
        case .mounted:
            guard Self.identityMatches(spec, observation) else { return (.blocked, "identity mismatch") }
            if spec.backend == .apfsImage && (observation.failure != .none || observation.writeProbe == .failed) {
                return (.blocked, "recovery required (\(observation.failure.rawValue)). Waiting for safe recovery.")
            }
            if observation.failure != .none { return (.degraded, "probe: \(observation.failure.rawValue)") }
            if spec.backend == .rclone && observation.dirtyWrites == .unknown {
                return (.degraded, "Rclone queue not verified")
            }
            if let queue = observation.transfers, queue.errors > 0 || queue.cacheFull {
                return (.degraded, "write-back failed or cache full")
            }
            if observation.probe == .failed { return (.degraded, "read failed") }
            guard observation.probe == .passed else { return (.unknown, "read not verified") }
            if spec.backend == .apfsImage && spec.readOnly != true {
                guard observation.writeProbe == .passed, observation.filesystemID != nil else {
                    return (.degraded, "mounted and readable, write not verified")
                }
                return (.healthy, "client write, sync and read verified, remote write-back unknown")
            }
            return (.healthy, "identity and read verified")
        }
    }
    @discardableResult
    public func observe(_ id: MountID, _ observation: Observation) throws -> MountSnapshot {
        samples[id, default: 0] &+= 1
        return try record(id, observation)
    }

    public func beginObservation(_ id: MountID) throws -> ObservationTicket {
        guard topology.mounts[id] != nil else { throw SafetyError.unknownMount }
        samples[id, default: 0] &+= 1
        return ObservationTicket(mount: id, generation: samples[id]!)
    }

    @discardableResult
    public func observe(_ ticket: ObservationTicket, _ observation: Observation) throws -> MountSnapshot {
        guard samples[ticket.mount] == ticket.generation else { throw SafetyError.observationChanged }
        return try observe(ticket.mount, observation)
    }

    private func record(_ id: MountID, _ observation: Observation) throws -> MountSnapshot {
        guard let spec = topology.mounts[id] else { throw SafetyError.unknownMount }
        revision += 1
        let (health, reason) = classify(spec, observation)
        let s = MountSnapshot(id: id, health: health, observation: observation, revision: revision,
                              observedAt: Date(), reason: reason)
        records[id] = Record(snapshot: s, monotonic: clock.now)
        return s
    }
    public func snapshots() -> [MountSnapshot] {
        let now = clock.now
        return records.values.map { record in
            let s = record.snapshot
            if let operation = operations.values.first(where: { $0.mount == s.id }) {
                let blocked = timedOut.contains(operation.id)
                return MountSnapshot(id: s.id, health: blocked ? .blocked : .recovering,
                                     observation: s.observation, revision: s.revision,
                                     observedAt: s.observedAt, reason: blocked ?
                                        "worker timed out; operation remains reserved" :
                                        "operation reserved; result not yet verified")
            }
            if record.monotonic.duration(to: now) > freshness {
                return MountSnapshot(id: s.id, health: .unknown, observation: s.observation, revision: s.revision,
                                     observedAt: s.observedAt, reason: "observation expired")
            }
            if s.health == .healthy {
                for dependency in topology.ancestors(of: s.id) {
                    guard let d = records[dependency],
                          d.monotonic.duration(to: now) <= freshness,
                          d.snapshot.health == .healthy,
                          !operations.values.contains(where: { $0.mount == dependency }) else {
                        return MountSnapshot(id: s.id, health: .degraded, observation: s.observation, revision: s.revision,
                                             observedAt: s.observedAt, reason: "backing dependency is not independently healthy")
                    }
                }
            }
            return s
        }.sorted { $0.id < $1.id }
    }
    private func current(_ id: MountID) throws -> MountSnapshot {
        guard let record = records[id], record.monotonic.duration(to: clock.now) <= freshness else {
            throw SafetyError.staleObservation(id)
        }
        return record.snapshot
    }
    private func requireSafe(_ id: MountID, _ mutation: Mutation) throws {
        try Self.checkSafety(mutation, for: id, in: topology) { try current($0) }
    }

    /// The single safety gate for user and scheduled mutations. The runtime calls it with
    /// its own freshness window; the interface calls it with published snapshots so that
    /// enabled controls never offer an operation the runtime would refuse.
    /// `snapshot` returns the current snapshot for a mount or throws `staleObservation`.
    public static func checkSafety(_ mutation: Mutation, for id: MountID, in topology: Topology,
                                   snapshot current: (MountID) throws -> MountSnapshot) throws {
        guard let spec = topology.mounts[id] else { throw SafetyError.unknownMount }
        let s = try current(id), o = s.observation
        // Every transitive dependency must be current and independently healthy.
        if mutation != .normalUnmount {
            for dep in topology.ancestors(of: id).sorted() {
                guard try current(dep).health == .healthy else { throw SafetyError.dependencyNotHealthy(dep) }
            }
        }
        if mutation == .mount {
            guard (o.presence == .absent && o.failure == .none) || o.resumableAttachment(spec) else { throw SafetyError.unsafePresence(id) }
            guard o.handles == .idle, o.dirtyWrites == .idle else { throw SafetyError.busyOrUnknown(id) }
            for dep in topology.descendants(of: id).sorted() {
                let child = try current(dep).observation
                if let image = topology.mounts[dep], child.permitsBackingMount(spec, image: image) { continue }
                guard child.presence == .absent, child.handles == .idle, child.dirtyWrites == .idle,
                      child.failure == .none else { throw SafetyError.dependentNotAbsent(dep) }
            }
            return
        }
        guard identityMatches(spec, o), o.filesystemID != nil
        else { throw SafetyError.unverifiedIdentity(id) }
        guard o.handles == .idle, o.dirtyWrites == .idle else { throw SafetyError.busyOrUnknown(id) }
        // A normal remount may handle verified read failures, not permission,
        // corruption, transport failure, or ambiguous/unknown I/O.
        if mutation == .normalRemount && o.failure != .none && !o.recoverableImage(spec) { throw SafetyError.unsafeFailure(id) }
        for dep in topology.descendants(of: id).sorted() {
            let child = try current(dep).observation
            guard child.presence == .absent, child.handles == .idle, child.dirtyWrites == .idle,
                  child.failure == .none else { throw SafetyError.dependentNotAbsent(dep) }
        }
    }
    public func relatedMounts(for id: MountID) throws -> [MountID] {
        guard topology.mounts[id] != nil else { throw SafetyError.unknownMount }
        return topology.operationScope(for: id).sorted()
    }

    public func operationEvidence(_ lease: OperationLease) throws -> Observation {
        try revalidate(lease)
        return try current(lease.mount).observation
    }

    public func reserve(_ id: MountID, _ mutation: Mutation, operationID: UUID = UUID()) throws -> OperationLease {
        guard topology.mounts[id] != nil else { throw SafetyError.unknownMount }
        let related = topology.operationScope(for: id)
        for operation in operations.values where !operation.related.isDisjoint(with: related) {
            throw SafetyError.operationInProgress(operation.mount)
        }
        try requireSafe(id, mutation)
        // Missing observations are never turned into optimistic permission.
        var revisions: [MountID: UInt64] = [:]
        for member in related.sorted() { revisions[member] = try current(member).revision }
        guard operations[operationID] == nil else { throw SafetyError.invalidLease }
        let lease = OperationLease(id: operationID, mount: id, mutation: mutation, revisions: revisions, related: related)
        operations[lease.id] = lease
        return lease
    }
    public func revalidate(_ lease: OperationLease) throws {
        guard operations[lease.id] == lease else { throw SafetyError.invalidLease }
        guard !timedOut.contains(lease.id) else { throw SafetyError.operationInProgress(lease.mount) }
        for (id, version) in lease.revisions {
            guard try current(id).revision == version else { throw SafetyError.observationChanged }
        }
        try requireSafe(lease.mount, lease.mutation)
    }
    public func markTimedOut(_ lease: OperationLease) throws {
        guard operations[lease.id] == lease else { throw SafetyError.invalidLease }
        timedOut.insert(lease.id)
    }

    func releaseUnstarted(_ lease: OperationLease) {
        guard operations[lease.id] == lease, verifications[lease.id] == nil,
              !timedOut.contains(lease.id) else { return }
        operations.removeValue(forKey: lease.id)
    }

    /// The backend may authorize reconciliation only after proving the OS
    /// operation has exited and classifying the journal's postcondition.
    public func releaseReconciled(operationID: UUID, mount: MountID) {
        guard let lease = operations[operationID], lease.mount == mount else { return }
        operations.removeValue(forKey: operationID)
        verifications.removeValue(forKey: operationID)
        timedOut.remove(operationID)
    }
    // Start final verification only after the actual operation has definitively
    // stopped. A timeout/cancellation is not proof of completion.
    public func beginVerification(_ lease: OperationLease) throws -> VerificationTicket {
        guard operations[lease.id] == lease else { throw SafetyError.invalidLease }
        let versions = Dictionary(uniqueKeysWithValues: lease.related.sorted().map {
            ($0, records[$0]?.snapshot.revision ?? 0)
        })
        let ticket = VerificationTicket(leaseID: lease.id, revisions: versions, nonce: UUID())
        verifications[lease.id] = ticket
        return ticket
    }
    @discardableResult
    public func finish(_ lease: OperationLease, ticket: VerificationTicket, verified: Observation) throws -> MountSnapshot {
        guard operations[lease.id] == lease, verifications[lease.id] == ticket,
              ticket.leaseID == lease.id else { throw SafetyError.invalidLease }
        for (id, version) in ticket.revisions where records[id]?.snapshot.revision != version {
            // An event arrived during final verification. Do not overwrite
            // newer evidence; retain the reservation and re-observe.
            throw SafetyError.observationChanged
        }
        let snapshot = try observe(lease.mount, verified)
        verifications.removeValue(forKey: lease.id)
        operations.removeValue(forKey: lease.id)
        timedOut.remove(lease.id)
        return snapshot
    }
}
