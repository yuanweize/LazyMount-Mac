import Foundation

public struct MountID: Hashable, Codable, Sendable, Comparable {
    public let rawValue: String
    public init(_ value: String) { rawValue = value }
    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

public enum Backend: String, Codable, Sendable {
    case smb, apfsImage, rclone
}

public struct MountSpec: Codable, Sendable, Equatable {
    public let id: MountID
    public let backend: Backend
    public let mountPoint: String
    public let expectedSource: String?
    public let expectedUUID: UUID?
    public let dependencies: Set<MountID>
    public let readOnly: Bool?
    public var recovery: ImageRecovery?

    public struct ImageRecovery: Codable, Sendable, Equatable {
        public let source: String
        public let volume: UUID
        public let forceDetach: Bool
        public let repair: Bool

        public init?(binding: MountSpec, forceDetach: Bool, repair: Bool) {
            guard binding.backend == .apfsImage, binding.readOnly != true,
                  let source = binding.expectedSource, let volume = binding.expectedUUID else { return nil }
            self.source = source
            self.volume = volume
            self.forceDetach = forceDetach
            self.repair = repair
        }
    }

    public var authorizedRecovery: ImageRecovery? {
        guard backend == .apfsImage, readOnly != true, let recovery,
              recovery.volume == expectedUUID, recovery.source == expectedSource else { return nil }
        return recovery
    }
    public init(id: MountID, backend: Backend, mountPoint: String, expectedSource: String? = nil,
                expectedUUID: UUID? = nil, dependencies: Set<MountID> = [], readOnly: Bool? = nil) {
        self.id = id; self.backend = backend; self.mountPoint = mountPoint
        self.expectedSource = expectedSource; self.expectedUUID = expectedUUID
        self.dependencies = dependencies; self.readOnly = readOnly
    }
    public var allowedFileSystems: Set<String> {
        switch backend {
        case .smb: ["smbfs"]
        case .apfsImage: ["apfs"]
        case .rclone: ["macfuse", "fuse", "fusefs", "osxfuse", "nfs"]
        }
    }
}

public enum TopologyError: Error, Equatable, Sendable {
    case invalidID(MountID), duplicateID(MountID), invalidMountPoint(MountID), duplicateMountPoint(String)
    case missingIdentity(MountID), missingDependency(MountID, MountID), cycle(MountID)
    case unsafeBacking(MountID), duplicateVolumeUUID(MountID)
}

public struct Topology: Sendable {
    public let mounts: [MountID: MountSpec]
    public init(_ specs: [MountSpec]) throws {
        var index: [MountID: MountSpec] = [:]
        var paths = Set<String>()
        var imageUUIDs = Set<UUID>()
        for spec in specs {
            guard !spec.id.rawValue.isEmpty, spec.id.rawValue.utf8.count <= 64,
                  spec.id.rawValue.utf8.allSatisfy({
                      (48...57).contains($0) || (65...90).contains($0) ||
                      (97...122).contains($0) || $0 == 45 || $0 == 95
                  }) else { throw TopologyError.invalidID(spec.id) }
            guard index[spec.id] == nil else { throw TopologyError.duplicateID(spec.id) }
            // No symlink resolution or filesystem access; config is lexically normalized.
            let parts = spec.mountPoint.split(separator: "/", omittingEmptySubsequences: false)
            guard spec.mountPoint.hasPrefix("/"), spec.mountPoint != "/", !spec.mountPoint.contains("\0"),
                  parts.dropFirst().allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
                throw TopologyError.invalidMountPoint(spec.id)
            }
            guard paths.insert(spec.mountPoint).inserted else { throw TopologyError.duplicateMountPoint(spec.mountPoint) }
            let hasSource = spec.expectedSource.map { !$0.isEmpty } ?? false
            guard spec.backend == .apfsImage ? spec.expectedUUID != nil && hasSource : hasSource else {
                throw TopologyError.missingIdentity(spec.id)
            }
            if spec.backend == .apfsImage, let uuid = spec.expectedUUID,
               !imageUUIDs.insert(uuid).inserted { throw TopologyError.duplicateVolumeUUID(spec.id) }
            index[spec.id] = spec
        }
        for spec in specs {
            for dep in spec.dependencies where index[dep] == nil { throw TopologyError.missingDependency(spec.id, dep) }
        }
        var visiting = Set<MountID>(), visited = Set<MountID>()
        func visit(_ id: MountID) throws {
            if visiting.contains(id) { throw TopologyError.cycle(id) }
            guard !visited.contains(id) else { return }
            visiting.insert(id)
            for dep in index[id]!.dependencies { try visit(dep) }
            visiting.remove(id); visited.insert(id)
        }
        for id in index.keys.sorted() { try visit(id) }
        mounts = index
        for spec in specs {
            let parents = ancestors(of: spec.id)
            for other in specs where other.id != spec.id {
                let underMount = spec.mountPoint.hasPrefix(other.mountPoint + "/")
                let backedByMount = spec.backend == .apfsImage &&
                    (spec.expectedSource?.hasPrefix(other.mountPoint + "/") ?? false)
                if (underMount || backedByMount) && !parents.contains(other.id) {
                    throw TopologyError.unsafeBacking(spec.id)
                }
            }
        }
    }
    public func ancestors(of id: MountID) -> Set<MountID> {
        var result = Set<MountID>(), work = Array(mounts[id]?.dependencies ?? [])
        while let current = work.popLast() {
            if result.insert(current).inserted { work += mounts[current]?.dependencies ?? [] }
        }
        return result
    }
    public func descendants(of id: MountID) -> Set<MountID> {
        Set(mounts.keys.filter { ancestors(of: $0).contains(id) })
    }

    public func operationScope(for id: MountID) -> Set<MountID> {
        ancestors(of: id).union(descendants(of: id)).union([id])
    }

    public var mountOrder: [MountID] {
        mounts.keys.sorted {
            let left = ancestors(of: $0).count
            let right = ancestors(of: $1).count
            return left == right ? $0 < $1 : left < right
        }
    }
}

public enum Probe: String, Codable, Sendable {
    case passed, failed, unknown
}
public enum Activity: String, Codable, Sendable {
    case idle, active, unknown
}
public enum Presence: String, Codable, Sendable {
    case mounted, absent, occupied, unreadable, unknown
}
public enum Health: String, Codable, Sendable {
    case unknown, healthy, degraded, offline, blocked, recovering
}
public enum FailureKind: String, Codable, Sendable {
    case none, recoveryRequired, invalidArgument, io, staleHandle, transport, permission, capacity, syncUnsupported, timeout, busy, identityMismatch, corruption, unknown
}
public struct Observation: Codable, Sendable, Equatable {
    public let presence: Presence
    public let filesystem: String?
    public let source: String?
    public let uuid: UUID?
    public let verifiedImageIdentity: String?
    public let filesystemID: FilesystemID?
    public let backendVersion: String?
    public let capacity: VolumeCapacity?
    public let transfers: TransferSnapshot?
    public let probe: Probe
    /// Client-side evidence only. A successful fsync does not attest server durability.
    public internal(set) var writeProbe: Probe?
    public var writeBack: Probe { .unknown }
    public let handles: Activity
    public let dirtyWrites: Activity
    public private(set) var failure: FailureKind
    public var smbReconnectCount: UInt64?

    public func resumableAttachment(_ spec: MountSpec) -> Bool {
        spec.backend == .apfsImage && presence == .unknown && failure == .busy &&
            backendVersion == "DiskImages2" && uuid == spec.expectedUUID && uuid != nil &&
            verifiedImageIdentity == spec.expectedSource && verifiedImageIdentity != nil &&
            handles == .idle && dirtyWrites == .idle
    }

    /// Adding an absent share cannot detach its child. Permit this one direction
    /// when DiskImages2 still owns exactly the pinned, dependent image.
    public func permitsBackingMount(_ share: MountSpec, image: MountSpec) -> Bool {
        guard share.backend == .smb, image.backend == .apfsImage,
              image.dependencies.contains(share.id), image.expectedUUID != nil,
              image.expectedSource?.hasPrefix(share.mountPoint + "/") == true,
              backendVersion == "DiskImages2", dirtyWrites == .idle else { return false }
        return resumableAttachment(image) ||
            (MountCoordinator.identityMatches(image, self) && filesystemID != nil &&
             (failure == .none || recoverableImage(image) || failure == .transport))
    }

    public func recoverableImage(_ spec: MountSpec) -> Bool {
        spec.backend == .apfsImage && spec.readOnly != true && backendVersion == "DiskImages2" &&
            MountCoordinator.identityMatches(spec, self) && filesystemID != nil &&
            [.invalidArgument, .io, .staleHandle].contains(failure)
    }

    public func holdingWriteFailure(_ cause: FailureKind) -> Self {
        var copy = self
        copy.failure = cause
        copy.writeProbe = nil
        return copy
    }
    public init(presence: Presence, filesystem: String? = nil, source: String? = nil, uuid: UUID? = nil,
                verifiedImageIdentity: String? = nil, probe: Probe = .unknown, handles: Activity = .unknown, dirtyWrites: Activity = .unknown,
                failure: FailureKind = .none, filesystemID: FilesystemID? = nil,
                backendVersion: String? = nil, capacity: VolumeCapacity? = nil,
                transfers: TransferSnapshot? = nil, writeProbe: Probe? = nil) {
        self.presence = presence; self.filesystem = filesystem; self.source = source; self.uuid = uuid
        self.verifiedImageIdentity = verifiedImageIdentity
        self.filesystemID = filesystemID
        self.backendVersion = backendVersion
        self.capacity = capacity
        self.transfers = transfers
        self.writeProbe = writeProbe
        self.probe = probe; self.handles = handles; self.dirtyWrites = dirtyWrites; self.failure = failure
    }
}
public struct TransferSnapshot: Codable, Equatable, Sendable {
    public let queued: Int
    public let uploads: Int
    public let errors: Int
    public let cacheBytes: UInt64
    public let cacheFull: Bool

    public init(queued: Int, uploads: Int, errors: Int, cacheBytes: UInt64, cacheFull: Bool) {
        self.queued = queued
        self.uploads = uploads
        self.errors = errors
        self.cacheBytes = cacheBytes
        self.cacheFull = cacheFull
    }
}
public struct VolumeCapacity: Codable, Sendable, Equatable {
    public let totalBytes: UInt64
    public let availableBytes: UInt64

    public init(totalBytes: UInt64, availableBytes: UInt64) {
        self.totalBytes = totalBytes
        self.availableBytes = availableBytes
    }
}
public struct FilesystemID: Codable, Hashable, Sendable {
    public let first: Int32
    public let second: Int32
    public init(_ first: Int32, _ second: Int32) {
        self.first = first
        self.second = second
    }
}
public struct MountSnapshot: Codable, Sendable, Equatable {
    public let id: MountID
    public let health: Health
    public let observation: Observation
    public let revision: UInt64
    public let observedAt: Date
    public let reason: String

    public static func pendingRecovery(_ id: MountID) -> Self {
        Self(id: id, health: .blocked, observation: Observation(presence: .unknown, failure: .recoveryRequired),
             revision: 0, observedAt: .distantPast, reason: "Recovery required. Pending operation has no observation.")
    }

    public func requiringRecovery() -> Self {
        let evidence = observation.holdingWriteFailure(.recoveryRequired)
        return Self(id: id, health: .blocked, observation: evidence, revision: revision,
                    observedAt: observedAt, reason: "Recovery required. Stop writes and verify the pending operation offline.")
    }
}
