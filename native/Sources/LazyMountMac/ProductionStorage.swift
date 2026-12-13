import Darwin
import Foundation
import Security
import LazyMountCore

enum SMBIdentity {
    static func equivalent(_ value: String, _ expected: String) -> Bool {
        guard let actual = URLComponents(string: "smb:" + value),
              let target = URLComponents(string: "smb:" + expected),
              let host = actual.host, let expectedHost = target.host,
              let account = actual.user, let expectedAccount = target.user,
              host.caseInsensitiveCompare(expectedHost) == .orderedSame,
              account == expectedAccount, actual.path == target.path,
              (actual.port ?? 445) == (target.port ?? 445),
              actual.password == nil || actual.password == "",
              actual.query == nil, actual.fragment == nil else { return false }
        return true
    }
}

extension ProductionWorker {
    private enum MountLocation {
        case directory, createLeaf, standardVolume
    }

    static func observe(_ spec: MountSpec, configuration: NativeConfiguration, state: Int32,
                        inspectHandles: Bool) async -> Observation {
        do {
            let inventory = try await NativeInventory().capture()
            let rows = inventory.mounts.filter { $0.mountPoint == spec.mountPoint }
            guard rows.count <= 1 else { return Observation(presence: .unknown, failure: .identityMismatch) }
            guard let item = rows.first else {
                if spec.backend == .apfsImage, let image = spec.expectedSource,
                   try DiskImages.attached(image) != nil {
                    // An offline attached image still holds the backing share.
                    return Observation(presence: .unknown, failure: .busy)
                }
                if spec.backend == .rclone, try ManagedRclone.activeRecord(spec.id, state: state) != nil {
                    return Observation(presence: .unknown, failure: .busy)
                }
                _ = try verifiedLocation(spec, inventory: inventory)
                return Observation(presence: .absent, handles: .idle, dirtyWrites: .idle)
            }

            let result = await WorkerObservation.capture(spec)
            guard matches(spec, observation: result), item.filesystemID == result.filesystemID else {
                return result
            }
            var handles: Activity = .unknown
            if inspectHandles {
                do {
                    try verifyNoHandles(spec.mountPoint)
                    handles = .idle
                } catch ProductionBackendError.busy { handles = .active }
                catch { handles = .unknown }
            }
            let dirty: Activity
            var transfers: TransferSnapshot?
            switch spec.backend {
            case .smb, .apfsImage:
                // The native protocols have no independent userspace queue.
                // Kernel dirt and remote durability are settled by normal
                // unmount and its result, never by this flag alone.
                dirty = .idle
            case .rclone:
                if let profile = configuration.profile(for: spec.id),
                   let endpoint = configuration.rcloneEndpoints?[spec.id.rawValue],
                   let sample = try? await ManagedRclone.verifiedSample(spec, profile: profile, endpoint: endpoint,
                                                                        state: state) {
                    dirty = sample.activity
                    transfers = sample.transfers
                } else {
                    dirty = .unknown
                }
            }
            let latest = try await NativeInventory().capture()
            guard latest.mounts.filter({ $0.mountPoint == spec.mountPoint }) == [item] else {
                return Observation(presence: .unknown, failure: .identityMismatch)
            }
            return Observation(presence: .mounted, filesystem: result.filesystem, source: result.source,
                               uuid: result.uuid, verifiedImageIdentity: result.verifiedImageIdentity,
                               probe: result.probe, handles: handles, dirtyWrites: dirty, failure: result.failure,
                               filesystemID: result.filesystemID, backendVersion: result.backendVersion,
                               capacity: result.capacity, transfers: transfers)
        } catch ProductionBackendError.unsafeTarget {
            return Observation(presence: .occupied, failure: .identityMismatch)
        } catch {
            return Observation(presence: .unknown, failure: LocalPath.failure(error))
        }
    }

    private static func verifiedLocation(_ spec: MountSpec, inventory: InventorySnapshot) throws -> MountLocation {
        guard LocalPath.canonical(spec.mountPoint),
              !inventory.mounts.contains(where: {
                  $0.mountPoint == spec.mountPoint || $0.mountPoint.hasPrefix(spec.mountPoint + "/")
              }) else { throw ProductionBackendError.unsafeTarget }
        do {
            let fd = try LocalPath.openDirectory(spec.mountPoint)
            defer { close(fd) }
            let fsid = try LocalPath.filesystemID(fd)
            guard inventory.mounts.contains(where: { $0.filesystemID == fsid && $0.isLocal && $0.filesystem == "apfs" }),
                  LocalPath.ownedDirectory(fd), try LocalPath.isEmpty(fd) else {
                throw ProductionBackendError.unsafeTarget
            }
            return .directory
        } catch let error as POSIXError where error.code == .ENOENT {
            let parent = URL(fileURLWithPath: spec.mountPoint).deletingLastPathComponent().path
            let fd = try LocalPath.openDirectory(parent)
            defer { close(fd) }
            let fsid = try LocalPath.filesystemID(fd)
            guard inventory.mounts.contains(where: { $0.filesystemID == fsid && $0.isLocal && $0.filesystem == "apfs" })
            else { throw ProductionBackendError.unsafeTarget }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & 0o022 == 0 else {
                throw ProductionBackendError.unsafeTarget
            }
            if parent == "/Volumes", info.st_uid == 0, spec.backend != .rclone { return .standardVolume }
            guard info.st_uid == getuid() else { throw ProductionBackendError.unsafeTarget }
            return .createLeaf
        }
    }

    private static func prepareLocation(_ spec: MountSpec, inventory: InventorySnapshot) throws -> MountLocation {
        let location = try verifiedLocation(spec, inventory: inventory)
        if location == .createLeaf {
            let url = URL(fileURLWithPath: spec.mountPoint)
            let parent = try LocalPath.openDirectory(url.deletingLastPathComponent().path)
            defer { close(parent) }
            guard LocalPath.ownedDirectory(parent) else { throw ProductionBackendError.unsafeTarget }
            guard mkdirat(parent, url.lastPathComponent, 0o700) == 0 else { throw LocalPath.error() }
            guard try verifiedLocation(spec, inventory: inventory) == .directory else {
                throw ProductionBackendError.unsafeTarget
            }
            return .directory
        }
        return location
    }

    static func connect(_ spec: MountSpec, profile: StorageProfile, configuration: NativeConfiguration,
                        state: Int32, stateURL: URL, dependencies: [MountID: FilesystemID],
                        beforeMutation: () throws -> Void) async throws {
        let inventory = try await NativeInventory().capture()
        let location = try prepareLocation(spec, inventory: inventory)
        switch spec.backend {
        case .smb:
            guard profile.engine == .netFS, let smb = profile.smb, let url = smb.url,
                  let source = spec.expectedSource,
                  !inventory.mounts.contains(where: { $0.filesystem == "smbfs" &&
                      SMBIdentity.equivalent($0.source, source) })
            else { throw ProductionBackendError.unsupported }
            if location == .standardVolume, spec.mountPoint != "/Volumes/" + smb.share {
                throw ProductionBackendError.unsafeTarget
            }
            let password = try Keychain.smbMountPassword(smb)
            try await NetFSMounter.mount(url: url, point: spec.mountPoint, account: smb.account, password: password,
                                         explicitDirectory: location == .directory, allowLoopback: smb.host == "127.0.0.1",
                                         beforeRequest: {
                let latest = try await NativeInventory().capture()
                guard try verifiedLocation(spec, inventory: latest) == location,
                      !latest.mounts.contains(where: {
                          $0.filesystem == "smbfs" && SMBIdentity.equivalent($0.source, source)
                      }) else { throw ProductionBackendError.identityChanged }
                try beforeMutation()
            })
        case .apfsImage:
            guard profile.engine == .diskImages2, let path = spec.expectedSource, let pin = spec.expectedUUID,
                  try DiskImages.attached(path) == nil else { throw ProductionBackendError.identityChanged }
            try verifyImageBacking(path, configuration: configuration, expected: dependencies, inventory: inventory)
            try beforeMutation()
            try DiskImages.attachOffline(path, inheritedLock: STDERR_FILENO)
            guard let image = try DiskImages.identity(path: path, pin: pin),
                  image.mountPoint == nil, image.backend == "DiskImages2" else {
                throw ProductionBackendError.identityChanged
            }
            let latest = try await NativeInventory().capture()
            try verifyImageBacking(path, configuration: configuration, expected: dependencies, inventory: latest)
            _ = try verifiedLocation(spec, inventory: latest)
            try DiskImages.check(["mount", "-mountPoint", spec.mountPoint, image.volume], inheritedLock: STDERR_FILENO)
        case .rclone:
            guard location == .directory, let endpoint = configuration.rcloneEndpoints?[spec.id.rawValue] else {
                throw ProductionBackendError.authenticationUnavailable
            }
            try await ManagedRclone.start(spec, profile: profile, endpoint: endpoint, state: state, stateURL: stateURL,
                                          beforeMutation: beforeMutation)
        }
    }

    private static func verifyImageBacking(_ imagePath: String, configuration: NativeConfiguration,
                                           expected: [MountID: FilesystemID], inventory: InventorySnapshot) throws {
        guard LocalPath.canonical(imagePath), let parent = imagePath.split(separator: "/").last,
              !parent.isEmpty else { throw ProductionBackendError.unsafeTarget }
        let url = URL(fileURLWithPath: imagePath)
        let parentFD = try LocalPath.openDirectory(url.deletingLastPathComponent().path)
        defer { close(parentFD) }
        let descriptor = openat(parentFD, url.lastPathComponent, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else { throw LocalPath.error() }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT == S_IFREG || info.st_mode & S_IFMT == S_IFDIR)
        else { throw ProductionBackendError.unsafeTarget }
        let fsid = try LocalPath.filesystemID(descriptor)
        let matches = inventory.mounts.filter { $0.filesystemID == fsid }
        let expectedBacking = configuration.mounts.filter {
            imagePath.hasPrefix($0.mountPoint + "/")
        }.max { $0.mountPoint.count < $1.mountPoint.count }
        if let backing = expectedBacking {
            guard backing.backend == .smb, expected[backing.id] == fsid,
                  matches.count == 1, let mounted = matches.first, mounted.filesystem == "smbfs",
                  mounted.mountPoint == backing.mountPoint, let source = backing.expectedSource,
                  SMBIdentity.equivalent(mounted.source, source) else {
                throw ProductionBackendError.dependencyChanged
            }
        } else {
            guard matches.contains(where: { $0.isLocal && $0.filesystem == "apfs" }) else {
                throw ProductionBackendError.dependencyChanged
            }
        }
    }

    static func disconnect(_ spec: MountSpec, profile: StorageProfile, configuration: NativeConfiguration,
                           state: Int32, expectedID: FilesystemID, beforeMutation: () throws -> Void) async throws {
        let snapshot = try await NativeInventory().capture()
        let rows = snapshot.mounts.filter { $0.mountPoint == spec.mountPoint }
        guard rows.count == 1, let mounted = rows.first, mounted.filesystemID == expectedID,
              !snapshot.mounts.contains(where: { $0.mountPoint.hasPrefix(spec.mountPoint + "/") })
        else { throw ProductionBackendError.identityChanged }
        try verifyNoHandles(spec.mountPoint)
        switch spec.backend {
        case .smb:
            guard let source = spec.expectedSource, mounted.filesystem == "smbfs",
                  SMBIdentity.equivalent(mounted.source, source) else {
                throw ProductionBackendError.identityChanged
            }
            try await normalUnmount(mounted, beforeMutation: beforeMutation)
        case .apfsImage:
            guard let path = spec.expectedSource, let pin = spec.expectedUUID,
                  let disk = try DiskImages.identity(path: path, pin: pin),
                  disk.mountPoint == spec.mountPoint, disk.backend == "DiskImages2",
                  mounted.source == "/dev/" + disk.volume,
                  let image = try DiskImages.attached(path),
                  let entities = image["system-entities"] as? [[String: Any]] else {
                throw ProductionBackendError.identityChanged
            }
            let devices = Set(entities.compactMap { $0["dev-entry"] as? String })
            let latest = try await NativeInventory().capture()
            guard latest.mounts.filter({ devices.contains($0.source) }) == [mounted],
                  try DiskImages.identity(path: path, pin: pin) == disk else {
                throw ProductionBackendError.identityChanged
            }
            try beforeMutation()
            try DiskImages.check(["eject", disk.wholeDisk], inheritedLock: STDERR_FILENO)
        case .rclone:
            guard let endpoint = configuration.rcloneEndpoints?[spec.id.rawValue] else {
                throw ProductionBackendError.authenticationUnavailable
            }
            try beforeMutation()
            try await ManagedRclone.disconnect(spec, profile: profile, endpoint: endpoint, mounted: mounted, state: state)
        }
    }

    static func normalUnmount(_ mounted: NativeMount, beforeMutation: () throws -> Void = {}) async throws {
        let latest = try await NativeInventory().capture()
        guard latest.mounts.filter({ $0.mountPoint == mounted.mountPoint }) == [mounted],
              !latest.mounts.contains(where: { $0.mountPoint.hasPrefix(mounted.mountPoint + "/") })
        else { throw ProductionBackendError.identityChanged }
        try beforeMutation()
        guard unmount(mounted.mountPoint, 0) == 0 else { throw LocalPath.error() }
    }

    static func verifyNoHandles(_ point: String) throws {
        let response = try ToolProcess.run("/usr/sbin/lsof", ["-nP", "+f", "--", point], captureErrors: true)
        guard response.stderr.isEmpty else { throw ProductionBackendError.unsuccessful }
        if response.status == 0, !response.stdout.isEmpty { throw ProductionBackendError.busy }
        guard response.status == 1, response.stdout.isEmpty else { throw ProductionBackendError.unsuccessful }
    }
}
