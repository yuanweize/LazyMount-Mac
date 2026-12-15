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

enum SMBSession {
    static func reconnectCount(_ output: String) -> UInt64? {
        for line in output.split(separator: "\n") {
            let fields = line.split(whereSeparator: \.isWhitespace)
            if fields.count == 2, fields[0] == "SESSION_RECONNECT_COUNT" { return UInt64(fields[1]) }
        }
        return nil
    }

    static func count(at point: String) -> UInt64? {
        guard let result = try? ToolProcess.run("/usr/bin/smbutil", ["statshares", "-m", point]),
              result.status == 0 else { return nil }
        return reconnectCount(String(decoding: result.stdout, as: UTF8.self))
    }
}

extension ProductionWorker {
    private enum MountLocation {
        case directory, createLeaf, standardVolume
    }

    static func observe(_ spec: MountSpec, configuration: NativeConfiguration, state: Int32,
                        inspectHandles: Bool, verifyWrite: Bool = false,
                        probeDeadline: TimeInterval? = nil) async -> Observation {
        do {
            let inventory = try await NativeInventory().capture()
            let rows = inventory.mounts.filter { $0.mountPoint == spec.mountPoint }
            guard rows.count <= 1 else { return Observation(presence: .unknown, failure: .identityMismatch) }
            guard let item = rows.first else {
                if spec.backend == .apfsImage, let image = spec.expectedSource,
                   try DiskImages.attached(image) != nil {
                    // It still holds the share. Only this image may resume the attach.
                    _ = try verifiedLocation(spec, inventory: inventory)
                    guard let disk = try DiskImages.identity(path: image, pin: spec.expectedUUID),
                          disk.mountPoint == nil, disk.backend == "DiskImages2" else {
                        return Observation(presence: .unknown, failure: .identityMismatch)
                    }
                    return Observation(presence: .unknown, uuid: disk.uuid, verifiedImageIdentity: image,
                                       handles: .idle, dirtyWrites: .idle, failure: .busy,
                                       backendVersion: disk.backend)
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
            if spec.readOnly == true && !item.isReadOnly {
                return result.holdingWriteFailure(.permission)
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
            var write: Probe?
            var failure = result.failure
            if verifyWrite && spec.backend == .apfsImage && spec.readOnly != true &&
                result.probe == .passed && failure == .none {
                do {
                    guard !item.isReadOnly, let image = spec.expectedSource,
                          result.backendVersion == "DiskImages2" else { throw POSIXError(.EROFS) }
                    let topology = try configuration.topology()
                    let shares = configuration.mounts.filter {
                        $0.backend == .smb && topology.ancestors(of: spec.id).contains($0.id)
                    }
                    func sessions() throws -> [UInt64] {
                        try shares.map {
                            guard let count = SMBSession.count(at: $0.mountPoint) else { throw POSIXError(.ENOTCONN) }
                            return count
                        }
                    }
                    let parents = try await validateDependencies(spec, mutation: .mount, configuration: configuration,
                                                                 topology: topology, state: state, checkingMount: false)
                    let before = try sessions()
                    let current = try await NativeInventory().capture()
                    try verifyImageBacking(image, configuration: configuration, expected: parents, inventory: current)
                    #if DEBUG
                    if spec.mountPoint.hasPrefix("/private/tmp/lazymount-production-fixture-"),
                       try PrivateFiles.read("fixture-einval", from: state) == Data((spec.expectedUUID?.uuidString ?? "").utf8) {
                        throw POSIXError(.EINVAL)
                    }
                    #endif
                    try ImageWriteProbe.check(item, deadline: probeDeadline ?? 0)
                    guard try sessions() == before else { throw POSIXError(.ESTALE) }
                    try verifyImageBacking(image, configuration: configuration, expected: parents,
                                           inventory: try await NativeInventory().capture())
                    write = .passed
                } catch ProductionBackendError.transportUnavailable {
                    write = .failed
                    failure = .transport
                } catch is ProductionBackendError {
                    write = .failed
                    failure = .identityMismatch
                } catch {
                    write = .failed
                    failure = LocalPath.failure(error)
                }
            }
            let session = spec.backend == .smb && !inspectHandles ? SMBSession.count(at: item.mountPoint) : nil
            let latest = try await NativeInventory().capture()
            guard latest.mounts.filter({ $0.mountPoint == spec.mountPoint }) == [item] else {
                return Observation(presence: .unknown, failure: .identityMismatch)
            }
            var observation = Observation(presence: .mounted, filesystem: result.filesystem, source: result.source,
                               uuid: result.uuid, verifiedImageIdentity: result.verifiedImageIdentity,
                               probe: result.probe, handles: handles, dirtyWrites: write == .failed ? .unknown : dirty, failure: failure,
                               filesystemID: result.filesystemID, backendVersion: result.backendVersion,
                               capacity: result.capacity, transfers: transfers, writeProbe: write)
            observation.smbReconnectCount = session
            return observation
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
                        resume: Bool = false, fixture: String? = nil,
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
            let password = try fixture ?? Keychain.smbMountPassword(smb)
            try await NetFSMounter.mount(url: url, point: spec.mountPoint, account: smb.account, password: password,
                                         explicitDirectory: location == .directory, allowLoopback: smb.host == "127.0.0.1",
                                         readOnly: spec.readOnly == true,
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
                  (try DiskImages.attached(path) != nil) == resume else { throw ProductionBackendError.identityChanged }
            try verifyImageBacking(path, configuration: configuration, expected: dependencies, inventory: inventory)
            try beforeMutation()
            if !resume {
                try DiskImages.attachOffline(path, readOnly: spec.readOnly == true, inheritedLock: STDERR_FILENO)
            }
            guard let image = try DiskImages.identity(path: path, pin: pin),
                  image.mountPoint == nil, image.backend == "DiskImages2" else {
                throw ProductionBackendError.identityChanged
            }
            let latest = try await NativeInventory().capture()
            try verifyImageBacking(path, configuration: configuration, expected: dependencies, inventory: latest)
            _ = try verifiedLocation(spec, inventory: latest)
            let info = try DiskImages.plist(DiskImages.diskutil, ["info", "-plist", image.volume])
            guard info["WritableMedia"] as? Bool == (spec.readOnly != true) else {
                throw ProductionBackendError.identityChanged
            }
            // diskutil requires an existing -mountPoint. DA creates standard /Volumes leaves.
            if location == .standardVolume {
                guard let name = info["VolumeName"] as? String, spec.mountPoint == "/Volumes/" + name else {
                    throw ProductionBackendError.unsafeTarget
                }
            }
            let command = location == .standardVolume ? ["mount", image.volume] :
                ["mount", "-mountPoint", spec.mountPoint, image.volume]
            func offline() async throws {
                let current = try await NativeInventory().capture()
                try verifyImageBacking(path, configuration: configuration, expected: dependencies, inventory: current)
                _ = try verifiedLocation(spec, inventory: current)
                guard try DiskImages.identity(path: path, pin: pin) == image else {
                    throw ProductionBackendError.identityChanged
                }
                try beforeMutation()
            }
            try await offline()
            do { try DiskImages.check(command, inheritedLock: STDERR_FILENO) }
            catch ToolError.unsuccessfulCommand {
                try await offline()
                // A surviving device can retain the old SMB file handles even
                // after NetFS has mounted a new session. Check the filesystem
                // only through a fresh attachment if the resumed mount failed.
                if resume, configuration.mounts.contains(where: {
                    $0.backend == .smb && dependencies[$0.id] != nil && path.hasPrefix($0.mountPoint + "/")
                }) {
                    guard let entries = try DiskImages.attached(path)?["system-entities"] as? [[String: Any]] else {
                        throw ProductionBackendError.identityChanged
                    }
                    let devices = Set(entries.compactMap { $0["dev-entry"] as? String })
                    let snapshot = try await NativeInventory().capture()
                    guard devices.contains("/dev/" + image.wholeDisk),
                          !snapshot.mounts.contains(where: { devices.contains($0.source) || $0.source == "/dev/" + image.volume })
                    else { throw ProductionBackendError.busy }
                    try await offline()
                    do { try DiskImages.check(["eject", image.wholeDisk], inheritedLock: STDERR_FILENO) }
                    catch ToolError.unsuccessfulCommand { throw ProductionBackendError.ordinaryReleaseFailed }
                    guard try DiskImages.attached(path) == nil else { throw ProductionBackendError.releaseFailed }
                    // Only one retry. Re-enter the normal backing, UUID and location checks.
                    return try await connect(spec, profile: profile, configuration: configuration, state: state,
                                             stateURL: stateURL, dependencies: dependencies, resume: false,
                                             beforeMutation: beforeMutation)
                }
                let check = ["verifyVolume", image.volume]
                let report = try ToolProcess.run(DiskImages.diskutil, check, inheritedLock: STDERR_FILENO)
                guard report.status != 0 else { throw ProductionBackendError.unsuccessful }
                // A busy disk, live verification or an I/O failure is not proof of corruption.
                let output = String(decoding: report.stdout, as: UTF8.self)
                guard spec.authorizedRecovery?.repair == true,
                      confirmedOfflineDamage(output, volume: image.volume) else {
                    throw ProductionBackendError.offlineCheckFailed
                }
                try await offline()
                do {
                    try DiskImages.check(["repairVolume", image.volume], inheritedLock: STDERR_FILENO)
                    try await offline()
                    try DiskImages.check(check, inheritedLock: STDERR_FILENO)
                } catch { throw ProductionBackendError.repairFailed }
                try await offline()
                try DiskImages.check(command, inheritedLock: STDERR_FILENO)
            }
        case .rclone:
            guard location == .directory, let endpoint = configuration.rcloneEndpoints?[spec.id.rawValue] else {
                throw ProductionBackendError.authenticationUnavailable
            }
            try await ManagedRclone.start(spec, profile: profile, endpoint: endpoint, state: state, stateURL: stateURL,
                                          beforeMutation: beforeMutation)
        }
    }

    static func confirmedOfflineDamage(_ report: String, volume: String) -> Bool {
        let lines = report.lowercased().split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        let checks = lines.filter { $0.hasPrefix("performing fsck_apfs ") }
        let exits = lines.filter { $0.hasPrefix("file system check exit code") }
        let exclusions = ["live mode", "could not freeze", "i/o error", "input/output error", "no space",
                          "busy", "not responding", "timed out", "unrepairable", "cannot be repaired",
                          "failed to read", "could not read", "00000000-0000-0000-0000-000000000000"]
        return checks == ["performing fsck_apfs -n -x /dev/r" + volume] &&
            exits == ["file system check exit code is 8"] &&
            lines.contains { $0.hasPrefix("error: ") && ($0.contains("invalid") || $0.contains("corrupt")) } &&
            !exclusions.contains { report.lowercased().contains($0) }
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
                           state: Int32, expectedID: FilesystemID, allowFallback: Bool = false,
                           disposable: Bool = false, beforeMutation: () throws -> Void) async throws {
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
            do {
                #if DEBUG
                if disposable, allowFallback, try PrivateFiles.read("fixture-refuse-eject", from: state) != nil {
                    guard unlinkat(state, "fixture-refuse-eject", 0) == 0 else { throw LocalPath.error() }
                    throw ToolError.unsuccessfulCommand
                }
                #endif
                try DiskImages.check(["eject", disk.wholeDisk], inheritedLock: STDERR_FILENO)
            }
            catch ToolError.unsuccessfulCommand {
                guard allowFallback, spec.authorizedRecovery?.forceDetach == true else {
                    throw ProductionBackendError.ordinaryReleaseFailed
                }
                // Never escalate while an uninterruptible request is visible.
                let tasks = try ToolProcess.run("/bin/ps", ["-axo", "state="], captureErrors: true)
                guard tasks.status == 0, tasks.stderr.isEmpty, !tasks.stdout.isEmpty,
                      !String(decoding: tasks.stdout, as: UTF8.self).split(whereSeparator: \.isWhitespace)
                        .contains(where: { $0.hasPrefix("U") }) else { throw ProductionBackendError.releaseFailed }
                try verifyNoHandles(spec.mountPoint)
                let again = try await NativeInventory().capture()
                guard again.mounts.filter({ devices.contains($0.source) }) == [mounted],
                      !again.mounts.contains(where: { $0.mountPoint.hasPrefix(spec.mountPoint + "/") }),
                      try DiskImages.identity(path: path, pin: pin) == disk else {
                    throw ProductionBackendError.identityChanged
                }
                try beforeMutation()
                guard try ToolProcess.run("/usr/bin/hdiutil", ["detach", "/dev/" + disk.wholeDisk, "-force"],
                                          inheritedLock: STDERR_FILENO).status == 0 else {
                    throw ProductionBackendError.releaseFailed
                }
            }
            guard try DiskImages.attached(path) == nil else { throw ProductionBackendError.releaseFailed }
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
