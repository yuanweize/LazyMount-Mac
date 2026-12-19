import Darwin
import Foundation
import LazyMountCore
import OSLog

/// Runs the existing-credential check in the same helper used by a mount.
/// Only counts and classified errors leave the helper.
public enum CredentialAvailability {
    public enum BackgroundAccessStatus: String, Sendable, Equatable {
        /// The signed, noninteractive worker read its configured credential.
        case verified
        /// The item exists, but macOS requires an interactive Keychain approval.
        case keychainAuthorizationRequired
        /// The configured credential is missing or was rejected; this is not a TCC prompt.
        case credentialUnavailable
        /// The worker did not produce a classified answer in time.
        case unavailable

        public var isVerified: Bool { self == .verified }
    }

    private static let log = Logger(subsystem: "org.lazymount.native", category: "smb-authorization")
    /// Prompt only on a user gesture. A second noninteractive worker checks
    /// whether the grant actually survives the end of the first process.
    public static func backgroundAccess(_ id: MountID, revision: String,
                                        authorize: Bool = false) async -> BackgroundAccessStatus {
        let request = ProductionRead(id: id, revision: revision, directory: NativeConfiguration.directory.path)
        let worker = WorkerProcess.service
        for prompt in authorize ? [true, false] : [false] {
            var outcome: BackgroundAccessStatus?
            let check: IORequest = prompt ? .authorizeExisting(request) : .credentialAvailability(request)
            for await event in worker.run(check, timeout: .seconds(prompt ? 90 : 5), reply: IOReply.self) {
                switch event {
                case .timedOut: return .unavailable
                case .exited(let workerResult):
                    guard let reply = (try? workerResult.get())?.production else { return .unavailable }
                    switch reply.error {
                    case nil: outcome = .verified
                    case .keychainAuthorizationRequired: outcome = .keychainAuthorizationRequired
                    case .authenticationUnavailable: outcome = .credentialUnavailable
                    default: outcome = .unavailable
                    }
                }
            }
            guard outcome == .verified else { return outcome ?? .unavailable }
        }
        return .verified
    }

    /// A real SMB login in the service's worker, without a mount. With a nil
    /// password it uses the saved credential exactly as the service would.
    public static func smbAuthentication(_ profile: SMBProfile, password: String? = nil,
                                         worker: WorkerProcess = .service) async -> SMBAuthenticationResult {
        for await event in worker.run(.smbAuthentication(profile, password), timeout: .seconds(40), reply: IOReply.self) {
            switch event {
            case .timedOut: return .failed
            case .exited(let result):
                return (try? result.get())?.smbAuthentication ?? .failed
            }
        }
        return .failed
    }

    public static func existingSMB(worker: WorkerProcess = WorkerProcess()) async throws -> [String: Int] {
        try await checkSMB(freshSession: false, worker: worker)
    }

    public static func freshReadOnlySMB(worker: WorkerProcess = WorkerProcess()) async throws -> [String: Int] {
        try await checkSMB(freshSession: true, worker: worker)
    }

    private static func checkSMB(freshSession: Bool, worker: WorkerProcess) async throws -> [String: Int] {
        let directory = NativeConfiguration.directory
        let config = try NativeConfigurationStore(directory: directory).load()
        var counts: [String: Int] = [:]
        for spec in config.configuration.mounts where spec.backend == .smb {
            let request = ProductionRead(id: spec.id, revision: config.revision, directory: directory.path)
            var expired = false
            let task = freshSession ? IORequest.freshSMBCredentialSession(request, nil) : .credentialAvailability(request)
            for await event in worker.run(task, timeout: .seconds(freshSession ? 45 : 5), reply: IOReply.self) {
                switch event {
                case .timedOut: expired = true
                case .exited(let result):
                    let key: String
                    if expired { key = "timedOut" }
                    else if let reply = (try? result.get())?.production {
                        key = reply.error?.rawValue ?? (freshSession ? "verifiedAndUnmounted" : "accessible")
                    }
                    else { key = "unavailable" }
                    counts[key, default: 0] += 1
                }
            }
        }
        return counts
    }

    public static func verifyCandidate(id: MountID, revision: String, reference: CredentialReference,
                                       worker: WorkerProcess = WorkerProcess()) async -> ProductionBackendError? {
        guard SMBCredentialProvisioning.isManaged(reference) else { return .unauthorized }
        let request = ProductionRead(id: id, revision: revision, directory: NativeConfiguration.directory.path)
        var expired = false
        for await event in worker.run(.freshSMBCredentialSession(request, reference), timeout: .seconds(45),
                                      reply: IOReply.self) {
            switch event {
            case .timedOut: expired = true
            case .exited(let result):
                guard !expired, let reply = (try? result.get())?.production else { return .operationRecoveryRequired }
                return reply.error
            }
        }
        return .operationRecoveryRequired
    }

    /// Validate a second, read-only session at a private, unique mountpoint.
    /// The current production mount and its dependents are used as invariants.
    static func verifyFreshSession(_ request: ProductionRead, candidate: CredentialReference? = nil) async throws {
        let (configuration, topology, spec) = try request.load()
        guard request.stateURL.path == NativeConfiguration.directory.path,
              spec.backend == .smb, let source = spec.expectedSource,
              let smb = configuration.profile(for: spec.id)?.smb, let url = smb.url else {
            throw ProductionBackendError.unsupported
        }
        let state = try PrivateFiles.directory(request.stateURL, create: false)
        defer { close(state) }
        // The native Active writer holds this lock for its whole lifetime.
        let lock = try ProductionAuthority.acquire("production.lock", in: state)
        defer { close(lock) }
        let initial = try await NativeInventory().capture()
        let mounted = initial.mounts.filter { $0.mountPoint == spec.mountPoint && $0.filesystem == "smbfs" &&
            SMBIdentity.equivalent($0.source, source) }
        guard mounted.count == 1, let original = mounted.first else { throw ProductionBackendError.identityChanged }
        let dependentPaths = Set(topology.descendants(of: spec.id).compactMap { topology.mounts[$0]?.mountPoint })
        let dependents = initial.mounts.filter { dependentPaths.contains($0.mountPoint) }
        let password: String?
        if let candidate {
            guard SMBCredentialProvisioning.applies(candidate, to: smb) else {
                throw ProductionBackendError.unauthorized
            }
            password = try Keychain.password(service: candidate.service, account: candidate.account)
        } else {
            password = try Keychain.smbMountPassword(smb)
        }
        log.info("The SMB preflight acquired its credential policy")
        let location = try SMBPreflightLocation.prepare(id: spec.id, revision: request.revision, state: state)
        defer { location.closeRoot() }
        let point = location.path
        guard !initial.mounts.contains(where: { $0.mountPoint == point || $0.mountPoint.hasPrefix(point + "/") })
        else { throw ProductionBackendError.operationRecoveryRequired }
        let read: Result<Void, any Error>
        do {
            try await NetFSMounter.mount(url: url, point: point, account: smb.account, password: password,
                                         explicitDirectory: true, browse: false, readOnly: true,
                                         requireFreshSession: true, beforeRequest: {
                _ = try request.load()
                let boundary = try await NativeInventory().capture()
                guard boundary.mounts.contains(original),
                      boundary.mounts.filter({ dependentPaths.contains($0.mountPoint) }) == dependents,
                      !boundary.mounts.contains(where: { $0.mountPoint == point || $0.mountPoint.hasPrefix(point + "/") })
                else { throw ProductionBackendError.identityChanged }
                try location.verifyEmpty()
            })
            read = .success(())
        } catch {
            log.error("The SMB preflight could not open its read-only session; outcome \(ProductionWorker.classify(error).rawValue, privacy: .public)")
            read = .failure(error)
        }
        let snapshot = try await NativeInventory().capture()
        let candidates = snapshot.mounts.filter { $0.mountPoint == point }
        if candidates.isEmpty {
            guard snapshot.mounts.contains(original),
                  snapshot.mounts.filter({ dependentPaths.contains($0.mountPoint) }) == dependents,
                  !snapshot.mounts.contains(where: { $0.filesystem == "smbfs" &&
                      SMBIdentity.equivalent($0.source, source) && !initial.mounts.contains($0) })
            else { throw ProductionBackendError.identityChanged }
            if case .failure(let error) = read {
                guard !(error is FixtureError) else { throw ProductionBackendError.operationRecoveryRequired }
                try location.finish(state: state)
                throw error
            }
            throw ProductionBackendError.identityChanged
        }
        guard candidates.count == 1, let check = candidates.first, check.filesystem == "smbfs",
              check.filesystemID != original.filesystemID, check.isReadOnly,
              SMBIdentity.equivalent(check.source, source) else { throw ProductionBackendError.identityChanged }
        let readAccess: Result<Void, any Error> = Result {
            let fd = try LocalPath.openDirectory(check.mountPoint)
            defer { close(fd) }
            guard try LocalPath.filesystemID(fd) == check.filesystemID else {
                throw ProductionBackendError.identityChanged
            }
            _ = try LocalPath.isEmpty(fd)
        }
        try await ProductionWorker.normalUnmount(check)
        let after = try await NativeInventory().capture()
        guard !after.mounts.contains(where: { $0.mountPoint == point }), after.mounts.contains(original),
              after.mounts.filter({ dependentPaths.contains($0.mountPoint) }) == dependents
        else { throw ProductionBackendError.operationRecoveryRequired }
        try location.finish(state: state)
        try read.get()
        try readAccess.get()
        log.notice("The SMB preflight verified a fresh read-only session and unloaded it")
    }
}
