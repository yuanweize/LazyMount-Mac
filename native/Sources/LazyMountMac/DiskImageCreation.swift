import Darwin
import Foundation
import LazyMountCore
import os

public struct DiskImageCreationPlan: Codable, Equatable, Sendable {
    public let destination: String
    public let volumeName: String
    public let capacityBytes: UInt64
    public let smbBacking: MountID?

    public init(destination: String, volumeName: String, capacityBytes: UInt64, smbBacking: MountID? = nil) {
        self.destination = destination
        self.volumeName = volumeName
        self.capacityBytes = capacityBytes
        self.smbBacking = smbBacking
    }

    func validate() throws {
        guard LocalPath.canonical(destination),
              ConfigurationValue.validText(destination, maxBytes: 4096),
              URL(fileURLWithPath: destination).pathExtension.lowercased() == "sparsebundle",
              ConfigurationValue.validText(volumeName, maxBytes: 255),
              volumeName == volumeName.trimmingCharacters(in: .whitespacesAndNewlines),
              !volumeName.contains("/"), !volumeName.hasPrefix("-"),
              capacityBytes >= 128 * 1024 * 1024,
              capacityBytes % 512 == 0,
              capacityBytes <= UInt64(Int64.max) else {
            throw ProductionBackendError.unsafeTarget
        }
    }
}

public struct DiskImageCreationReceipt: Codable, Equatable, Sendable {
    public let destination: String
    public let volumeUUID: UUID
    public let capacityBytes: UInt64
    public let backingAvailableBytes: UInt64
}

struct DiskImageCreationWork: Codable, Sendable {
    let plan: DiskImageCreationPlan
    let configurationRevision: String
    let directory: String
    let writer: WriterProof
    #if DEBUG
    var fixturePassword: String?
    #endif
}

extension ProductionMountBackend {
    /// Keep a revision pinned even if a worker outlives its runtime.
    public static func withImageCreationIdle<T>(in directory: URL, _ commit: () throws -> T) throws -> T {
        let state = try PrivateFiles.directory(directory, create: false)
        defer { close(state) }
        let lock = try ProductionAuthority.acquire("image-create.lock", in: state)
        defer { close(lock) }
        try DiskImageBuilder.verifyNoUnresolvedBackingUse(nil, state: state)
        return try commit()
    }
}

/// Blocking creation belongs in the lease-bearing I/O process. It may attach
/// the private staged image for identity verification, but never mounts it.
enum DiskImageBuilder {
    private struct Journal: Codable {
        enum Phase: String, Codable { case prepared, identified, detached, publishing, published }
        let destination: String
        let staging: String
        let backing: MountID?
        var phase: Phase
        var uuid: UUID?
        var plan: DiskImageCreationPlan?
        var revision: String?
        var parent: Parent?
        var stage: Parent?
        var image: Parent?
    }

    private struct Parent: Codable, Equatable {
        let device: Int32
        let inode: UInt64
        let filesystem: FilesystemID
    }

    private static let journalName = "disk-image-creation.json"

    static func verifyNoUnresolvedBackingUse(_ scope: Set<MountID>?, state: Int32) throws {
        guard let data = try PrivateFiles.read(journalName, from: state) else { return }
        let journal = try JSONDecoder().decode(Journal.self, from: data)
        guard journal.phase != .published else { return }
        if let scope {
            guard let backing = journal.backing, scope.contains(backing) else { return }
        }
        throw ProductionBackendError.operationRecoveryRequired
    }

    static func create(_ work: DiskImageCreationWork) async throws -> DiskImageCreationReceipt {
        let directory = URL(fileURLWithPath: work.directory, isDirectory: true)
        let state = try PrivateFiles.directory(directory, create: false)
        defer { close(state) }
        let config = try NativeConfigurationStore(directory: directory).load()
        guard config.revision == work.configurationRevision else { throw ProductionBackendError.configurationChanged }
        if work.writer.disposable {
            guard ProductionWorker.isDisposable(config.configuration, under: directory),
                  work.plan.destination.hasPrefix(directory.path + "/")
            else { throw ProductionBackendError.unauthorized }
        }
        return try await perform(work, configuration: config.configuration, state: state,
                                 diskLock: STDERR_FILENO, fence: {
            try ProductionAuthority.verify(work.writer, state: state, location: directory)
            guard try NativeConfigurationStore(directory: directory).load().revision == work.configurationRevision
            else { throw ProductionBackendError.configurationChanged }
        })
    }

    private static func perform(_ work: DiskImageCreationWork, configuration: NativeConfiguration, state: Int32,
                                diskLock: Int32, fence: () throws -> Void) async throws -> DiskImageCreationReceipt {
        let plan = work.plan
        try plan.validate()
        try fence()
        let lock = try ProductionAuthority.acquire("image-create.lock", in: state)
        defer { close(lock) }
        let topology = try configuration.requireOperational()
        var mountLocks: [Int32] = []
        defer { mountLocks.forEach { close($0) } }
        if let backing = plan.smbBacking {
            guard topology.mounts[backing]?.backend == .smb else { throw ProductionBackendError.dependencyChanged }
            let scope = topology.operationScope(for: backing)
            for id in scope.sorted() {
                mountLocks.append(try ProductionAuthority.acquire("operation-\(id.rawValue).lock", in: state))
            }
            try ProductionWorker.requireCompletedOperations(scope, in: state)
        }
        let prior = try PrivateFiles.read(journalName, from: state).map { try JSONDecoder().decode(Journal.self, from: $0) }
        let pending = prior?.phase == .published ? nil : prior
        if let pending {
            guard pending.plan == plan, pending.revision == work.configurationRevision,
                  pending.phase == .detached || pending.phase == .publishing,
                  pending.uuid != nil, pending.image != nil else {
                throw ProductionBackendError.operationRecoveryRequired
            }
        }

        let destination = URL(fileURLWithPath: plan.destination, isDirectory: true)
        let storage = destination.deletingLastPathComponent()
        let parent = try LocalPath.openDirectory(storage.path)
        defer { close(parent) }
        let before = try identity(parent)
        let available = try await checkBacking(plan, topology: topology, parent: parent)
        if pending == nil {
            guard available > plan.capacityBytes else { throw ProductionBackendError.capacityExceeded }
            try requireFree(destination.lastPathComponent, in: parent)
            let help = try ToolProcess.run(DiskImages.diskutil, ["image", "create", "blank", "--help"])
            let synopsis = String(decoding: help.stdout, as: UTF8.self)
            guard help.status == 0, synopsis.contains("UDSB"), synopsis.contains("--plist"),
                  synopsis.contains("--volumeName") else { throw ProductionBackendError.unsupported }
        }
        let publication: SMBImagePublication?
        if let backing = plan.smbBacking {
            guard let profile = configuration.profile(for: backing)?.smb, let spec = topology.mounts[backing],
                  profile.matches(spec.expectedSource) else { throw ProductionBackendError.dependencyChanged }
            _ = try SMBImagePublication.relative(plan.destination, under: spec.mountPoint)
            let password: String?
            #if DEBUG
            if work.writer.disposable {
                password = work.fixturePassword
            } else {
                password = try Keychain.smbMountPassword(profile)
            }
            #else
            password = try Keychain.smbMountPassword(profile)
            #endif
            guard let password else { throw ProductionBackendError.authenticationUnavailable }
            publication = try SMBImagePublication(profile: profile, mountPoint: spec.mountPoint, password: password)
        } else {
            publication = nil
        }

        let prefix = ".lazymount-image-stage-"
        let stageLeaf = pending.map { URL(fileURLWithPath: $0.staging).lastPathComponent }
            ?? prefix + UUID().uuidString.lowercased()
        let stage = storage.appendingPathComponent(stageLeaf, isDirectory: true)
        let stagedImage = stage.appendingPathComponent("volume.sparsebundle", isDirectory: true)
        try fence()
        try requirePath(storage.path, expected: before)
        if let pending {
            guard pending.destination == destination.path, pending.backing == plan.smbBacking,
                  pending.parent == before, pending.staging == stage.path, stageLeaf.hasPrefix(prefix),
                  UUID(uuidString: String(stageLeaf.dropFirst(prefix.count))) != nil
            else { throw ProductionBackendError.operationRecoveryRequired }
        } else if mkdirat(parent, stageLeaf, 0o700) != 0 { throw LocalPath.error() }
        var retainStage = pending != nil
        var ownedStage: Parent?
        defer {
            // This can remove only the empty directory created by this request.
            // An uncertain image remains in its stage for review.
            if !retainStage, let ownedStage, (try? requirePath(stage.path, expected: ownedStage)) != nil {
                _ = unlinkat(parent, stageLeaf, AT_REMOVEDIR)
            }
        }
        let stageDescriptor = openat(parent, stageLeaf, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard stageDescriptor >= 0 else { throw LocalPath.error() }
        defer { close(stageDescriptor) }
        guard LocalPath.ownedDirectory(stageDescriptor, privateOnly: true) else {
            throw ProductionBackendError.unsafeTarget
        }
        let stageIdentity = try identity(stageDescriptor)
        guard pending == nil || pending?.stage == stageIdentity else {
            throw ProductionBackendError.operationRecoveryRequired
        }
        ownedStage = stageIdentity
        guard stageIdentity.filesystem == before.filesystem else { throw ProductionBackendError.identityChanged }
        var journal = pending ?? Journal(destination: destination.path, staging: stage.path, backing: plan.smbBacking,
                              phase: .prepared, uuid: nil, plan: plan, revision: work.configurationRevision,
                              parent: before, stage: stageIdentity)

        func save(_ phase: Journal.Phase, uuid: UUID? = nil) throws {
            journal.phase = phase
            journal.uuid = uuid
            try PrivateFiles.write(JSONEncoder().encode(journal), name: journalName, in: state, replace: true)
            guard fsync(state) == 0 else { throw LocalPath.error() }
        }
        func retainFences() async throws {
            try fence()
            try requirePath(storage.path, expected: before)
            try requirePath(stage.path, expected: stageIdentity)
            _ = try await checkBacking(plan, topology: topology, parent: parent)
            try fence()
        }

        func verifyDetached(_ path: String, pin: UUID?) async throws -> UUID {
            guard let identity = journal.image else { throw ProductionBackendError.identityChanged }
            try requirePath(path, expected: identity)
            guard try DiskImages.attached(path) == nil else { throw ProductionBackendError.identityChanged }
            try DiskImages.attachOffline(path, inheritedLock: diskLock)
            guard let disk = try DiskImages.identity(path: path, pin: pin),
                  disk.backend == "DiskImages2", disk.mountPoint == nil else {
                throw ProductionBackendError.identityChanged
            }
            if pin == nil { try save(.identified, uuid: disk.uuid) }
            try await retainFences()
            try requirePath(path, expected: identity)
            guard try DiskImages.identity(path: path, pin: disk.uuid) == disk else {
                throw ProductionBackendError.identityChanged
            }
            try DiskImages.check(["eject", disk.wholeDisk], inheritedLock: diskLock)
            guard try DiskImages.attached(path) == nil else {
                throw ProductionBackendError.operationRecoveryRequired
            }
            return disk.uuid
        }

        try await retainFences()
        if let publication, let backing = plan.smbBacking, let profile = configuration.profile(for: backing)?.smb {
            try await publication.client.connectShare(name: profile.share, encrypted: true)
            do { try await publication.verify(stage.path, inode: stageIdentity.inode) }
            catch {
                try? await publication.client.disconnectShare(gracefully: true)
                throw error
            }
        }
        do {
            let receipt = try await publish()
            try await publication?.client.disconnectShare(gracefully: true)
            return receipt
        } catch {
            try? await publication?.client.disconnectShare(gracefully: true)
            if journal.phase == .published { throw ProductionBackendError.operationRecoveryRequired }
            // Keep the durable intent. Another request cannot erase the
            // evidence or act on a possibly attached staged image.
            let logger = Logger(subsystem: "org.lazymount.native", category: "disk-image-creation")
            let code = (error as? POSIXError)?.code.rawValue ?? 0
            let failure = ProductionWorker.classify(error).rawValue
            logger.error("Unresolved disk image creation phase=\(journal.phase.rawValue, privacy: .public) failure=\(failure, privacy: .public) errno=\(code, privacy: .public)")
            throw ProductionBackendError.operationRecoveryRequired
        }

        #if DEBUG
        func inject(_ fault: String) throws -> Bool {
            guard work.writer.disposable, publication != nil else { return false }
            return try PrivateFiles.read("fixture-fault", from: state) == Data(fault.utf8)
        }
        #endif

        func publish() async throws -> DiskImageCreationReceipt {
            if pending == nil {
                try requireFree(stagedImage.lastPathComponent, in: stageDescriptor)
                retainStage = true
                try save(.prepared)
                _ = try DiskImages.plist(DiskImages.diskutil, ["image", "create", "blank", "--plist", "--format", "UDSB",
                    "--size", String(plan.capacityBytes), "--fs", "APFS", "--volumeName", plan.volumeName, stagedImage.path],
                    inheritedLock: diskLock)
                try await retainFences()
                let image = openat(stageDescriptor, stagedImage.lastPathComponent,
                                   O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard image >= 0 else { throw LocalPath.error() }
                let imageIdentity = try Self.directoryIdentity(image)
                journal.image = imageIdentity
                guard imageIdentity.filesystem == before.filesystem,
                      try DiskImages.attached(stagedImage.path) == nil else {
                    throw ProductionBackendError.identityChanged
                }
                let uuid = try await verifyDetached(stagedImage.path, pin: nil)
                try save(.detached, uuid: uuid)
                #if DEBUG
                if try inject("exit-detached") { _exit(80) }
                #endif
            }
            guard let uuid = journal.uuid, let imageIdentity = journal.image else {
                throw ProductionBackendError.operationRecoveryRequired
            }
            try await retainFences()
            var staged = try exists(stagedImage.lastPathComponent, in: stageDescriptor)
            if let publication, pending?.phase == .publishing {
                // A terminated worker may have lost the server's acknowledgement.
                // Resolve on the server before trusting either cached pathname.
                if try await publication.exists(destination.path, inode: imageIdentity.inode) {
                    staged = false
                } else {
                    try await publication.verify(stagedImage.path, inode: imageIdentity.inode)
                    guard staged else { throw ProductionBackendError.operationRecoveryRequired }
                }
            }
            if staged {
                try requireFree(destination.lastPathComponent, in: parent)
                try requirePath(stagedImage.path, expected: imageIdentity)
                if pending != nil { _ = try await verifyDetached(stagedImage.path, pin: uuid) }
                try await retainFences()
                try requirePath(stagedImage.path, expected: imageIdentity)
                guard try DiskImages.attached(stagedImage.path) == nil else {
                    throw ProductionBackendError.identityChanged
                }
                try save(.publishing, uuid: uuid)
                if let publication {
                    #if DEBUG
                    if try inject("disconnect"), let backing = plan.smbBacking,
                       let profile = configuration.profile(for: backing)?.smb {
                        try interruptFixtureTransport(profile, state: state)
                    }
                    #endif
                    try await publication.rename(stagedImage.path, to: destination.path, inode: imageIdentity.inode)
                    #if DEBUG
                    if try inject("exit-renamed") { _exit(81) }
                    #endif
                } else {
                    guard renameatx_np(stageDescriptor, stagedImage.lastPathComponent, parent,
                                       destination.lastPathComponent, UInt32(RENAME_EXCL)) == 0
                    else { throw LocalPath.error() }
                }
            } else if journal.phase != .publishing {
                throw ProductionBackendError.operationRecoveryRequired
            }
            try await retainFences()
            if let publication {
                // A server-side rename may precede the kernel client's directory
                // cache invalidation. Retry observations only, never the rename.
                try await publication.verify(destination.path, inode: imageIdentity.inode)
                let deadline = ContinuousClock.now.advanced(by: .seconds(15))
                while true {
                    if try !exists(stagedImage.lastPathComponent, in: stageDescriptor),
                       try exists(destination.lastPathComponent, in: parent) { break }
                    guard ContinuousClock.now < deadline else { throw ProductionBackendError.operationRecoveryRequired }
                    try await Task.sleep(for: .milliseconds(200))
                }
                try await retainFences()
            }
            try requireFree(stagedImage.lastPathComponent, in: stageDescriptor)
            try requirePath(destination.path, expected: imageIdentity)
            if publication != nil || pending != nil {
                _ = try await verifyDetached(destination.path, pin: uuid)
                try await retainFences()
                try requirePath(destination.path, expected: imageIdentity)
            }
            guard fsync(stageDescriptor) == 0, fsync(parent) == 0 else { throw LocalPath.error() }
            try save(.published, uuid: uuid)
            retainStage = false
            return DiskImageCreationReceipt(destination: destination.path, volumeUUID: uuid,
                                            capacityBytes: plan.capacityBytes, backingAvailableBytes: available)
        }
    }

    #if DEBUG
    // Only the disposable I/O child owns this loopback TCP session. Drop the
    // transport without an SMB logoff, leaving the kernel NetFS mount intact.
    private static func interruptFixtureTransport(_ profile: SMBProfile, state: Int32) throws {
        guard profile.host == "127.0.0.1", profile.port > 1024, profile.share == "lazymountfixture"
        else { throw ProductionBackendError.unauthorized }
        let sockets = (0..<min(getdtablesize(), 1024)).filter { fd in
            var peer = sockaddr_in()
            var size = socklen_t(MemoryLayout<sockaddr_in>.size)
            let result = withUnsafeMutablePointer(to: &peer) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getpeername(fd, $0, &size) }
            }
            return result == 0 && peer.sin_family == AF_INET && peer.sin_addr.s_addr == inet_addr("127.0.0.1")
                && peer.sin_port == profile.port.bigEndian
        }
        guard sockets.count == 1, shutdown(sockets[0], SHUT_RDWR) == 0 else {
            throw ProductionBackendError.unsuccessful
        }
        try PrivateFiles.write(Data("interrupted".utf8), name: "fixture-transport", in: state, replace: false)
    }
    #endif

    private static func directoryIdentity(_ fd: Int32) throws -> Parent {
        defer { close(fd) }
        return try identity(fd)
    }

    private static func checkBacking(_ plan: DiskImageCreationPlan, topology: Topology, parent: Int32) async throws
        -> UInt64 {
        let id = try LocalPath.filesystemID(parent)
        let inventory = try await NativeInventory().capture()
        let matches = inventory.mounts.filter { $0.filesystemID == id }
        let parents = topology.mounts.values.filter { plan.destination.hasPrefix($0.mountPoint + "/") }
        let managed = parents.max { $0.mountPoint.count < $1.mountPoint.count }
        if let backing = plan.smbBacking {
            guard let source = managed?.expectedSource, managed?.id == backing,
                  matches.count == 1, let share = matches.first, share.mountPoint == managed?.mountPoint,
                  share.filesystem == "smbfs", !share.isReadOnly, SMBIdentity.equivalent(share.source, source)
            else { throw ProductionBackendError.dependencyChanged }
        } else {
            guard managed == nil,
                  let local = matches.first(where: { $0.isLocal && !$0.isReadOnly && $0.filesystem == "apfs" }),
                  try isPhysicalAPFS(local) else { throw ProductionBackendError.dependencyChanged }
        }
        guard let capacity = try LocalPath.volumeCapacity(parent) else {
            throw ProductionBackendError.capacityExceeded
        }
        return capacity.availableBytes
    }

    private static func isPhysicalAPFS(_ mount: NativeMount) throws -> Bool {
        guard let disk = DiskImages.diskName(mount.source),
              let volumes = try DiskImages.plist(DiskImages.diskutil, ["apfs", "list", "-plist"])["Containers"]
                as? [[String: Any]],
              let imageRows = try DiskImages.plist(DiskImages.hdiutil, ["info", "-plist"])["images"]
                as? [[String: Any]] else { return false }
        let matching = volumes.filter { container in
            (container["Volumes"] as? [[String: Any]])?.contains { $0["DeviceIdentifier"] as? String == disk } == true
        }
        guard matching.count == 1, let stores = matching.first?["PhysicalStores"] as? [[String: Any]],
              !stores.isEmpty else { return false }
        let storeIDs = Set(stores.compactMap { ($0["DeviceIdentifier"] as? String).flatMap(DiskImages.diskName) })
        guard storeIDs.count == stores.count else { return false }
        let attached = imageRows.flatMap { $0["system-entities"] as? [[String: Any]] ?? [] }
            .compactMap { ($0["dev-entry"] as? String).flatMap(DiskImages.diskName) }
        guard storeIDs.isDisjoint(with: attached) else { return false }
        return try storeIDs.allSatisfy { store in
            let partition = try DiskImages.plist(DiskImages.diskutil, ["info", "-plist", store])
            guard let whole = (partition["ParentWholeDisk"] as? String).flatMap(DiskImages.diskName),
                  !attached.contains(whole) else { return false }
            let device = try DiskImages.plist(DiskImages.diskutil, ["info", "-plist", whole])
            guard device["WholeDisk"] as? Bool == true else { return false }
            // Apple Fabric internal media on macOS 27 reports Unknown.
            let media = device["VirtualOrPhysical"] as? String
            return media == "Physical" || (media == "Unknown" && device["Internal"] as? Bool == true &&
                                           device["BusProtocol"] as? String == "Apple Fabric")
        }
    }

    private static func identity(_ fd: Int32) throws -> Parent {
        var statInfo = stat()
        guard fstat(fd, &statInfo) == 0 else { throw LocalPath.error() }
        return Parent(device: statInfo.st_dev, inode: statInfo.st_ino, filesystem: try LocalPath.filesystemID(fd))
    }

    private static func requirePath(_ path: String, expected: Parent) throws {
        let fd = try LocalPath.openDirectory(path)
        defer { close(fd) }
        guard try identity(fd) == expected else { throw ProductionBackendError.identityChanged }
    }

    private static func requireFree(_ leaf: String, in directory: Int32) throws {
        if try exists(leaf, in: directory) { throw ProductionBackendError.unsafeTarget }
    }

    private static func exists(_ leaf: String, in directory: Int32) throws -> Bool {
        var existing = stat()
        if fstatat(directory, leaf, &existing, AT_SYMLINK_NOFOLLOW) == 0 {
            return true
        }
        guard errno == ENOENT else { throw LocalPath.error() }
        return false
    }
}
