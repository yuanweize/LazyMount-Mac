import Darwin
import Foundation
import LazyMountCore

/// A verified process record remains usable after a runtime restart. An orphan
/// without a record blocks start and is never signalled based on its name.
enum ManagedRclone {
    struct ProcessIdentity: Codable, Equatable, Sendable {
        let pid: Int32
        let startedSeconds: UInt64
        let startedMicros: UInt64
        let executable: String

        static func capture(_ pid: Int32) -> Self? {
            guard pid > 1 else { return nil }
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size, info.pbi_uid == getuid()
            else { return nil }
            var path = [CChar](repeating: 0, count: 4096)
            let count = proc_pidpath(pid, &path, UInt32(path.count))
            guard count > 0 else { return nil }
            let name = String(decoding: path.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            // Foundation can shorten /private/tmp to /tmp. Use the same
            // physical path representation required by checked mount profiles.
            guard let real = realpath(name, nil) else {
                guard LocalPath.canonical(name) else { return nil }
                return Self(pid: pid, startedSeconds: info.pbi_start_tvsec, startedMicros: info.pbi_start_tvusec,
                            executable: name.hasPrefix("/tmp/") ? "/private" + name : name)
            }
            defer { free(real) }
            return Self(pid: pid, startedSeconds: info.pbi_start_tvsec, startedMicros: info.pbi_start_tvusec,
                        executable: String(cString: real))
        }
    }

    struct Record: Codable, Sendable {
        let owner: ProcessIdentity
        let mount: MountID
        let configuredEntry: String?
        let configPath: String
        let cachePath: String
        let remote: String
        let port: UInt16

        func matches(_ mount: MountID, _ profile: RcloneProfile, _ endpoint: RcloneEndpoint) -> Bool {
            self.mount == mount && (configuredEntry ?? owner.executable) == profile.executable &&
                configPath == profile.configPath && cachePath == profile.cachePath &&
                remote == profile.remote && port == endpoint.port
        }
    }

    static func activeRecord(_ id: MountID, state: Int32) throws -> Record? {
        guard let data = try PrivateFiles.read(recordName(id), from: state) else { return nil }
        let record = try JSONDecoder().decode(Record.self, from: data)
        guard record.mount == id else { throw ProductionBackendError.identityChanged }
        return ProcessIdentity.capture(record.owner.pid) == record.owner ? record : nil
    }

    static func verifiedSample(_ spec: MountSpec, profile: StorageProfile, endpoint: RcloneEndpoint,
                               state: Int32) async throws -> RcloneQueueStatus {
        guard let rclone = profile.rclone, let record = try activeRecord(spec.id, state: state),
              record.matches(spec.id, rclone, endpoint),
              try ownsListener(record.owner, port: endpoint.port) else {
            throw ProductionBackendError.pendingWrites
        }
        let response = try await RcloneStatus.sample(endpoint)
        guard response.processID == record.owner.pid, ProcessIdentity.capture(record.owner.pid) == record.owner,
              try ownsListener(record.owner, port: endpoint.port) else {
            throw ProductionBackendError.pendingWrites
        }
        return response
    }

    static func start(_ spec: MountSpec, profile: StorageProfile, endpoint: RcloneEndpoint,
                      state: Int32, stateURL: URL, beforeMutation: () throws -> Void) async throws {
        // Keep competing launch attempts from passing the process check
        // simultaneously, even when their storage DAG branches are disjoint.
        let admission = try ProductionAuthority.acquire("rclone-start.lock", in: state)
        defer { close(admission) }
        guard let tool = profile.rclone, tool.isValid, endpoint.valid, endpoint.vfs == tool.remote,
              [.rcloneFUSE, .rcloneNFS].contains(profile.engine),
              try activeRecord(spec.id, state: state) == nil else {
            throw ProductionBackendError.unsafeTarget
        }
        guard let resolved = RcloneDependencies.canonicalExecutable(RcloneDependencies.stableEntry(tool.executable)),
              let initialExecutable = RcloneDependencies.identity(resolved),
              let installation = try? await RcloneDependencies.inspect(tool.executable),
              installation.executable == resolved, installation.supports(profile.engine)
        else { throw ProductionBackendError.unsupported }
        try verifyRegular(tool.configPath, executable: false)
        // Check for the legacy writer before creating or opening the cache.
        try rejectUnmanaged(tool: tool)
        let live = try await NativeInventory().capture()
        let cacheFD = try openCache(tool.cachePath, inventory: live)
        defer { close(cacheFD) }
        guard LocalPath.ownedDirectory(cacheFD) else { throw ProductionBackendError.unsafeTarget }
        let cacheID = try LocalPath.filesystemID(cacheFD)
        guard live.mounts.contains(where: {
            $0.filesystemID == cacheID && $0.isLocal && ["apfs", "hfs"].contains($0.filesystem)
        }) else { throw ProductionBackendError.unsafeTarget }
        // External Rclone processes may share this cache through implicit
        // defaults. An existing process must go through the cutover audit.
        guard !live.mounts.contains(where: { $0.mountPoint == spec.mountPoint }),
              !(await TCPProbe.reachable(host: "127.0.0.1", port: endpoint.port, timeout: .milliseconds(500)))
        else { throw ProductionBackendError.unsafeTarget }

        let secret = try Keychain.ensureServicePassword(service: RcloneStatus.keychainService,
                                                        account: endpoint.keychainAccount)
        let hash = try ToolProcess.run("/usr/sbin/htpasswd", ["-n", "-i", "-B", endpoint.keychainAccount],
                                       input: Data((secret + "\n").utf8))
        guard hash.status == 0, !hash.stdout.isEmpty, hash.stdout.count <= 1024,
              String(decoding: hash.stdout, as: UTF8.self).hasPrefix(endpoint.keychainAccount + ":$2")
        else { throw ProductionBackendError.authenticationUnavailable }
        let htpasswd = "rclone-\(spec.id.rawValue).htpasswd"
        try PrivateFiles.write(hash.stdout, name: htpasswd, in: state, replace: true)
        let arguments = [profile.engine == .rcloneNFS ? "nfsmount" : "mount", tool.remote, spec.mountPoint] +
            tool.arguments + ["--config", tool.configPath, "--cache-dir", tool.cachePath, "--rc",
                              "--rc-addr", "127.0.0.1:\(endpoint.port)", "--rc-htpasswd",
                              stateURL.appendingPathComponent(htpasswd).path]
        try rejectUnmanaged(tool: tool)
        guard RcloneDependencies.canonicalExecutable(installation.entry) == installation.executable,
              RcloneDependencies.identity(installation.executable) == initialExecutable
        else { throw ProductionBackendError.identityChanged }
        try beforeMutation()
        guard RcloneDependencies.identity(installation.executable) == initialExecutable
        else { throw ProductionBackendError.identityChanged }
        let pid = try spawn(executable: installation.executable, arguments: arguments)
        // The child can be visible in the process table before proc_pidpath
        // exposes the exec image. Reap an early exit, but do not signal an
        // unconfirmed PID or treat it as safe to launch a second instance.
        let identityDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        var verifiedIdentity: ProcessIdentity?
        while .now < identityDeadline {
            var status: Int32 = 0
            if waitpid(pid, &status, WNOHANG) == pid { throw ProductionBackendError.unsuccessful }
            if let identity = ProcessIdentity.capture(pid), identity.executable == installation.executable {
                verifiedIdentity = identity
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        guard let identity = verifiedIdentity else { throw ProductionBackendError.operationRecoveryRequired }
        let record = Record(owner: identity, mount: spec.id, configuredEntry: tool.executable, configPath: tool.configPath,
                            cachePath: tool.cachePath, remote: tool.remote, port: endpoint.port)
        try PrivateFiles.write(JSONEncoder().encode(record), name: recordName(spec.id), in: state, replace: true)
        guard fsync(state) == 0 else { throw LocalPath.error() }
        let deadline = ContinuousClock.now.advanced(by: .seconds(40))
        while .now < deadline {
            var status: Int32 = 0
            if waitpid(pid, &status, WNOHANG) == pid || ProcessIdentity.capture(pid) != identity {
                throw ProductionBackendError.unsuccessful
            }
            let inventory = try await NativeInventory().capture()
            let rows = inventory.mounts.filter { $0.mountPoint == spec.mountPoint }
            if let row = rows.first {
                guard rows.count == 1, row.source == spec.expectedSource,
                      spec.allowedFileSystems.contains(row.filesystem) else {
                    throw ProductionBackendError.identityChanged
                }
                if (try? await verifiedSample(spec, profile: profile, endpoint: endpoint, state: state)) != nil { return }
            }
            try await Task.sleep(for: .milliseconds(500))
        }
        // A late mount may still be under the OS or Rclone. Keep its ownership
        // record and let the worker journal block a second start.
        throw ProductionBackendError.operationRecoveryRequired
    }

    static func disconnect(_ spec: MountSpec, profile: StorageProfile, endpoint: RcloneEndpoint,
                           mounted: NativeMount, state: Int32) async throws {
        guard let record = try activeRecord(spec.id, state: state),
              mounted.source == spec.expectedSource,
              spec.allowedFileSystems.contains(mounted.filesystem) else {
            throw ProductionBackendError.identityChanged
        }
        guard try await verifiedSample(spec, profile: profile, endpoint: endpoint, state: state).activity == .idle
        else { throw ProductionBackendError.pendingWrites }
        try ProductionWorker.verifyNoHandles(spec.mountPoint)
        try await ProductionWorker.normalUnmount(mounted)
        let deadline = ContinuousClock.now.advanced(by: .seconds(20))
        var sent = false
        while ProcessIdentity.capture(record.owner.pid) == record.owner && .now < deadline {
            let inventory = try await NativeInventory().capture()
            guard !inventory.mounts.contains(where: { $0.mountPoint == spec.mountPoint })
            else { throw ProductionBackendError.identityChanged }
            // Native nfsmount v1.72.1 force-unmounts on a signal unless its
            // external unmount callback ran. Wait for its own exit.
            if profile.engine == .rcloneFUSE, !sent,
               let sample = try? await verifiedSample(spec, profile: profile, endpoint: endpoint, state: state),
               sample.activity == .idle, ProcessIdentity.capture(record.owner.pid) == record.owner {
                guard kill(record.owner.pid, SIGTERM) == 0 else { throw LocalPath.error() }
                sent = true
            }
            try await Task.sleep(for: .milliseconds(500))
        }
        guard ProcessIdentity.capture(record.owner.pid) != record.owner else {
            throw ProductionBackendError.operationRecoveryRequired
        }
        let final = try await NativeInventory().capture()
        guard !final.mounts.contains(where: { $0.mountPoint == spec.mountPoint }) else {
            throw ProductionBackendError.identityChanged
        }
        if unlinkat(state, recordName(spec.id), 0) != 0 { throw LocalPath.error() }
    }

    private static func recordName(_ id: MountID) -> String { "rclone-\(id.rawValue).json" }

    private static func ownsListener(_ identity: ProcessIdentity, port: UInt16) throws -> Bool {
        guard ProcessIdentity.capture(identity.pid) == identity else { return false }
        let result = try ToolProcess.run("/usr/sbin/lsof",
            ["-nP", "-a", "-p", String(identity.pid), "-iTCP", "-sTCP:LISTEN", "-Fn"], captureErrors: true)
        let expected = "n127.0.0.1:\(port)"
        return result.status == 0 && result.stderr.isEmpty &&
            String(decoding: result.stdout, as: UTF8.self).split(separator: "\n").contains(Substring(expected))
    }

    private static func verifyRegular(_ path: String, executable: Bool) throws {
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              (info.st_uid == getuid() || (executable && info.st_uid == 0)),
              info.st_mode & (executable ? 0o022 : 0o077) == 0,
              !executable || access(path, X_OK) == 0 else { throw ProductionBackendError.unsafeTarget }
    }

    private static func openCache(_ path: String, inventory: InventorySnapshot) throws -> Int32 {
        do { return try LocalPath.openDirectory(path) }
        catch let err as POSIXError where err.code == .ENOENT {
            let target = URL(fileURLWithPath: path)
            let parent = try LocalPath.openDirectory(target.deletingLastPathComponent().path)
            defer { close(parent) }
            let location = try LocalPath.filesystemID(parent)
            guard LocalPath.ownedDirectory(parent),
                  inventory.mounts.contains(where: {
                      $0.filesystemID == location && $0.isLocal && ["apfs", "hfs"].contains($0.filesystem)
                  }) else { throw ProductionBackendError.unsafeTarget }
            guard mkdirat(parent, target.lastPathComponent, 0o700) == 0 else { throw LocalPath.error() }
            return try LocalPath.openDirectory(path)
        }
    }

    static func rejectUnmanaged(tool: RcloneProfile) throws {
        let result = try ToolProcess.run("/bin/ps", ["-axo", "pid=,uid=,comm="])
        guard result.status == 0 else { throw ProductionBackendError.pendingWrites }
        let name = URL(fileURLWithPath: tool.executable).lastPathComponent
        for line in String(decoding: result.stdout, as: UTF8.self).split(separator: "\n") {
            let fields = line.split(maxSplits: 2, whereSeparator: \.isWhitespace)
            guard fields.count == 3, UInt32(fields[1]) == getuid(),
                  URL(fileURLWithPath: String(fields[2])).lastPathComponent == name,
                  Int32(fields[0]) != nil else { continue }
            // Conservative until ownership can prove independent cache trees.
            throw ProductionBackendError.writerBusy
        }
    }

    private static func spawn(executable: String, arguments: [String]) throws -> Int32 {
        var attributes: posix_spawnattr_t?
        var actions: posix_spawn_file_actions_t?
        guard posix_spawnattr_init(&attributes) == 0 else { throw ProductionBackendError.unsuccessful }
        defer { posix_spawnattr_destroy(&attributes) }
        guard posix_spawn_file_actions_init(&actions) == 0 else { throw ProductionBackendError.unsuccessful }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID)) == 0,
              posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0) == 0,
              posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0) == 0,
              posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0) == 0
        else { throw ProductionBackendError.unsuccessful }

        var argv = ([executable] + arguments).map { strdup($0) } + [nil]
        let environment: [String] = ["HOME=" + NSHomeDirectory(), "PATH=/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL=C"]
        var env = environment.map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) }; env.forEach { free($0) } }
        guard argv.dropLast().allSatisfy({ $0 != nil }), env.dropLast().allSatisfy({ $0 != nil })
        else { throw ProductionBackendError.unsuccessful }
        var pid: Int32 = 0
        let result = posix_spawn(&pid, executable, &actions, &attributes, &argv, &env)
        guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: result) ?? .EIO) }
        return pid
    }
}
