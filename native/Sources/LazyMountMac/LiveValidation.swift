import Foundation
import Darwin
import LazyMountCore

public struct LiveValidationReport: Codable, Sendable {
    public let target: String
    public let filesystem: String?
    public let backend: String?
    public let availableBytes: UInt64?
    public let byteBudget: UInt64?
    public let files: [LiveValidationFile]
    public let concurrentFiles: Int
    public let elapsedSeconds: Double
    public let cleaned: Bool
    public let error: String?
    public var passed: Bool { error == nil && cleaned && !files.isEmpty && concurrentFiles == 32 }

    // Keep verified digests and cleanup evidence even if the worker exited late.
    func accountingForDeadline(_ late: Bool) -> Self {
        guard late, error == nil else { return self }
        return Self(target: target, filesystem: filesystem, backend: backend, availableBytes: availableBytes,
                    byteBudget: byteBudget, files: files, concurrentFiles: concurrentFiles,
                    elapsedSeconds: elapsedSeconds, cleaned: cleaned, error: "operationTimedOut")
    }
}

public struct LiveValidationFile: Codable, Sendable {
    public let bytes: Int
    public let sha256: String
    public let elapsedSeconds: Double
}

/// Authorized standalone workload on a mounted volume. This API has no path
/// for mount, detach, cache or repair operations.
public enum LiveValidation {
    public static func run(target: String, configuration: NativeConfiguration,
                           compact: Bool = false, worker: WorkerProcess = WorkerProcess()) async throws -> LiveValidationReport {
        guard let spec = configuration.mounts.first(where: { $0.id.rawValue == target }),
              [.smb, .apfsImage].contains(spec.backend) else { throw FixtureError.targetUnsafe }
        let base = try configuration.topology()
        let backs = base.ancestors(of: spec.id).compactMap { base.mounts[$0] }.sorted { $0.id < $1.id }
        var overDeadline = false
        for await event in worker.run(IORequest.liveWorkload(spec, backs, compact), timeout: .seconds(90), reply: IOReply.self) {
            switch event {
            case .timedOut: overDeadline = true
            case .exited(let result):
                guard let report = try result.get().liveWorkload else { throw ToolError.invalidReply }
                return report.accountingForDeadline(overDeadline)
            }
        }
        throw SafetyError.workerExitUnconfirmed
    }
}

enum LiveWorkload {
    // A privacy dialog or a filesystem probe can outlive the parent deadline.
    // Leave time for cleanup. Never interrupt a payload already being written.
    static func checkAdmission(since start: ContinuousClock.Instant,
                               now: ContinuousClock.Instant = .now) throws {
        try Task.checkCancellation()
        guard start.duration(to: now) < .seconds(85) else { throw SafetyError.operationTimedOut }
    }

    static func execute(_ spec: MountSpec, dependencies: [MountSpec], compact: Bool) async -> LiveValidationReport {
        let start = ContinuousClock.now
        var observed: Observation?
        var byteBudget: UInt64?
        var files: [LiveValidationFile] = []
        var small = 0
        var cleaned = false
        var failure: String?
        do {
            let config = try NativeConfiguration.load()
            let topology = try config.topology()
            guard [.smb, .apfsImage].contains(spec.backend), getuid() != 0,
                  topology.mounts[spec.id] == spec,
                  topology.ancestors(of: spec.id) == Set(dependencies.map(\.id)),
                  dependencies.allSatisfy({ topology.mounts[$0.id] == $0 }) else {
                throw FixtureError.targetUnsafe
            }
            let stateFD = try PrivateFiles.directory(NativeConfiguration.directory, create: false)
            defer { close(stateFD) }
            let lock = openat(stateFD, "validation.lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard lock >= 0 else { throw LocalPath.error() }
            defer { close(lock) }
            guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { throw FixtureError.busy }
            for dependency in dependencies {
                let state = await WorkerObservation.capture(dependency)
                guard dependency.backend == .smb, state.presence == .mounted,
                      state.probe == .passed, state.failure == .none else { throw FixtureError.targetUnsafe }
            }
            let state = await WorkerObservation.capture(spec)
            observed = state
            guard state.presence == .mounted, state.failure == .none, let id = state.filesystemID,
                  spec.backend == .apfsImage ? state.verifiedImageIdentity == spec.expectedSource :
                    state.source == spec.expectedSource,
                  let capacity = state.capacity else { throw FixtureError.identityMismatch }
            let root = try LocalPath.openDirectory(spec.mountPoint)
            defer { close(root) }
            guard try LocalPath.filesystemID(root) == id else { throw FixtureError.identityMismatch }
            let gib: UInt64 = 1024 * 1024 * 1024
            let mib: UInt64 = 1024 * 1024
            let budget = min(capacity.availableBytes / 25, capacity.totalBytes / 100,
                             capacity.availableBytes > 2 * gib ? capacity.availableBytes - 2 * gib : 0,
                             (compact ? 0 : gib) + 102 * mib)
            byteBudget = budget
            guard budget >= mib else { throw FixtureError.spaceBudget }
            try checkAdmission(since: start)
            let name = ".lazymount-validation-" + UUID().uuidString
            guard mkdirat(root, name, 0o700) == 0 else { throw LocalPath.error() }
            let fd = openat(root, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else {
                let error = LocalPath.error()
                cleaned = unlinkat(root, name, AT_REMOVEDIR) == 0
                throw error
            }
            defer { close(fd) }
            do {
                guard try LocalPath.filesystemID(fd) == id, try LocalPath.isEmpty(fd) else {
                    throw FixtureError.targetUnsafe
                }
                var remaining = budget - mib
                for candidate in [4096, 100 * Int(mib), Int(gib)] where UInt64(candidate) <= remaining {
                    guard let current = try LocalPath.volumeCapacity(fd),
                          current.availableBytes >= 2 * gib + UInt64(candidate) else { throw FixtureError.spaceBudget }
                    try checkAdmission(since: start)
                    let operationStart = ContinuousClock.now
                    let result = try FixtureWorker.payload(fd, size: candidate, write: true, sandboxedSMB: spec.backend == .smb)
                    files.append(LiveValidationFile(bytes: candidate, sha256: result.sha256,
                                                    elapsedSeconds: seconds(operationStart.duration(to: .now))))
                    remaining -= UInt64(candidate)
                }
                small = try await withThrowingTaskGroup(of: Int.self) { group in
                    for lane in 0..<4 {
                        group.addTask {
                            for n in 1...8 {
                                try checkAdmission(since: start)
                                _ = try FixtureWorker.payload(fd, size: 16 * n + lane, write: true,
                                                              sandboxedSMB: spec.backend == .smb)
                            }
                            return 8
                        }
                    }
                    var count = 0
                    for try await finished in group { count += finished }
                    return count
                }
            } catch {
                failure = sanitized(error)
            }
            let expected = [4096, 100 * Int(mib), Int(gib)] + (0..<4).flatMap { lane in
                (1...8).map { $0 * 16 + lane }
            }
            for size in expected {
                let file = "fixture-\(size).bin"
                if unlinkat(fd, file, 0) != 0, errno != ENOENT { failure = "cleanupIncomplete" }
            }
            var directoryStat = stat()
            var pathStat = stat()
            if fstat(fd, &directoryStat) == 0, fstatat(root, name, &pathStat, AT_SYMLINK_NOFOLLOW) == 0,
               directoryStat.st_ino == pathStat.st_ino, directoryStat.st_dev == pathStat.st_dev {
                cleaned = unlinkat(root, name, AT_REMOVEDIR) == 0
            }
            if !cleaned { failure = "cleanupIncomplete" }
        } catch { failure = sanitized(error) }
        return LiveValidationReport(target: spec.backend.rawValue, filesystem: observed?.filesystem,
                                    backend: observed?.backendVersion, availableBytes: observed?.capacity?.availableBytes,
                                    byteBudget: byteBudget, files: files, concurrentFiles: small,
                                    elapsedSeconds: seconds(start.duration(to: .now)), cleaned: cleaned, error: failure)
    }

    private static func sanitized(_ error: Error) -> String {
        if case SafetyError.operationTimedOut = error { return "operationTimedOut" }
        if let fixture = error as? FixtureError { return fixture.rawValue }
        if let posix = error as? POSIXError { return "posix-\(posix.code.rawValue)" }
        return String(describing: type(of: error))
    }

    private static func seconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }
}
